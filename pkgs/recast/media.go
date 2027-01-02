package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

// levelTag marks our own output, so a lost state database can't lead to
// encoding an encode again.
const levelTag = "RECAST"

// Media is what a probe of a file says.
type Media struct {
	Codec      string  `json:"codec"`
	Width      int     `json:"width"`
	Height     int     `json:"height"`
	Kbps       int     `json:"kbps"`
	Duration   float64 `json:"duration"`
	HDR        bool    `json:"hdr"`
	DV         bool    `json:"dv"`
	Interlaced bool    `json:"interlaced"`
	Level      Level   `json:"level"`
}

type ffprobeOut struct {
	Streams []struct {
		CodecType     string `json:"codec_type"`
		CodecName     string `json:"codec_name"`
		Width         int    `json:"width"`
		Height        int    `json:"height"`
		FieldOrder    string `json:"field_order"`
		ColorTransfer string `json:"color_transfer"`
		Packets       string `json:"nb_read_packets"`
		Disposition   struct {
			AttachedPic int `json:"attached_pic"`
		} `json:"disposition"`
		SideData []struct {
			Type string `json:"side_data_type"`
		} `json:"side_data_list"`
	} `json:"streams"`
	Format struct {
		Duration string            `json:"duration"`
		BitRate  string            `json:"bit_rate"`
		Tags     map[string]string `json:"tags"`
	} `json:"format"`
}

func ffprobe(ctx context.Context, file string, extra ...string) (*ffprobeOut, error) {
	args := append([]string{"-v", "error"}, extra...)
	args = append(args, "-show_streams", "-show_format", "-of", "json", "file:"+file)
	out, err := exec.CommandContext(ctx, "ffprobe", args...).Output()
	if err != nil {
		return nil, fmt.Errorf("ffprobe: %w", withStderr(err))
	}
	var p ffprobeOut
	return &p, json.Unmarshal(out, &p)
}

func withStderr(err error) error {
	var ee *exec.ExitError
	if errors.As(err, &ee) && len(ee.Stderr) > 0 {
		return fmt.Errorf("%w: %s", err, tail(string(ee.Stderr), 400))
	}
	return err
}

func tail(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) > n {
		s = "..." + s[len(s)-n:]
	}
	return s
}

func probe(ctx context.Context, file string) (Media, error) {
	p, err := ffprobe(ctx, file)
	if err != nil {
		return Media{}, err
	}
	return p.media()
}

func (p *ffprobeOut) media() (Media, error) {
	var m Media
	for _, s := range p.Streams {
		if s.CodecType != "video" || s.Disposition.AttachedPic == 1 {
			continue
		}
		m.Codec, m.Width, m.Height = s.CodecName, s.Width, s.Height
		m.HDR = s.ColorTransfer == "smpte2084" || s.ColorTransfer == "arib-std-b67"
		for _, d := range s.SideData {
			if strings.HasPrefix(d.Type, "DOVI") {
				m.DV = true
			}
		}
		switch s.FieldOrder {
		case "", "progressive", "unknown":
		default:
			m.Interlaced = true
		}
		break
	}
	if m.Codec == "" {
		return m, errors.New("no video stream")
	}
	m.Duration, _ = strconv.ParseFloat(p.Format.Duration, 64)
	bps, _ := strconv.Atoi(p.Format.BitRate)
	m.Kbps = bps / 1000
	for k, v := range p.Format.Tags {
		if strings.EqualFold(k, levelTag) {
			if _, ok := levelRank[Level(v)]; ok {
				m.Level = Level(v)
			}
		}
	}
	return m, nil
}

// class is by width: a 2.39:1 film is 1920x800 and still 1080p.
func (m Media) class() string {
	switch {
	case m.Width > 2000 || m.Height > 1200:
		return "2160"
	case m.Width > 1300 || m.Height > 750:
		return "1080"
	case m.Width > 900 || m.Height > 580:
		return "720"
	}
	return "480"
}

var containers = map[string]bool{".mkv": true, ".mp4": true, ".m4v": true}

func isVideo(name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".mkv", ".mp4", ".m4v", ".avi", ".iso", ".vob", ".ts", ".m2ts", ".mov", ".wmv", ".webm":
		return true
	}
	return false
}

// skipReason says why a file shouldn't be taken to level, or "".
func skipReason(s Skip, file string, m Media, level Level) string {
	switch {
	case levelRank[m.Level] >= levelRank[level]:
		return "already at level " + string(m.Level)
	case !containers[strings.ToLower(filepath.Ext(file))]:
		return "container " + strings.ToLower(filepath.Ext(file))
	case m.DV:
		return "Dolby Vision"
	case m.HDR && s.HDR:
		return "HDR"
	case s.MaxHeight > 0 && m.class() == "2160" && s.MaxHeight < 2160:
		return "4K"
	case m.Interlaced:
		return "interlaced"
	case m.Duration <= 0:
		return "unknown duration"
	}
	if level == LevelNormal {
		if m.Codec == "av1" {
			return "already AV1"
		}
		if limit := s.EfficientKbps[m.class()]; m.Codec == "hevc" && limit > 0 && m.Kbps <= limit {
			return fmt.Sprintf("HEVC already efficient (%d kbit/s)", m.Kbps)
		}
	}
	return ""
}

func encodeArgs(p Profile, crf int, m Media, level Level, in, out string) []string {
	a := []string{"-nostdin", "-v", "error", "-y", "-i", "file:" + in,
		// The first real video stream only (cover art is a video stream
		// too), and everything else as it is.
		"-map", "0:V:0", "-map", "0:a?", "-map", "0:s?", "-map", "0:t?",
		"-map_metadata", "0", "-map_chapters", "0",
		"-c", "copy",
		"-c:v", "libsvtav1", "-preset", strconv.Itoa(p.Preset), "-crf", strconv.Itoa(crf),
		"-pix_fmt", "yuv420p10le", "-g", "240", "-svtav1-params", "tune=0",
		"-fps_mode", "passthrough",
		// mkvmerge's statistics describe the old video.
		"-metadata:s:v:0", "BPS=", "-metadata:s:v:0", "BPS-eng=",
		"-metadata:s:v:0", "NUMBER_OF_BYTES=", "-metadata:s:v:0", "NUMBER_OF_BYTES-eng=",
		"-metadata", levelTag + "=" + string(level),
	}
	if p.MaxHeight > 0 && m.class() != "480" && m.Width > p.MaxHeight*16/9 {
		// By width, so a wide film lands on 1280x534, not 1720x720.
		a = append(a, "-vf", fmt.Sprintf("scale=%d:-2:flags=lanczos", p.MaxHeight*16/9))
	}
	if ext := strings.ToLower(filepath.Ext(out)); ext != ".mkv" {
		// MP4 has no attachments, and keeps unknown tags only when told to.
		a = append(a, "-movflags", "+faststart+use_metadata_tags")
	}
	return append(a, "file:"+out)
}

func run(ctx context.Context, name string, args ...string) error {
	cmd := exec.CommandContext(ctx, name, args...)
	var errb strings.Builder
	cmd.Stderr = &errb
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s: %w: %s", name, err, tail(errb.String(), 400))
	}
	return nil
}

type counts struct {
	video    int
	audio    []int
	subs     int
	duration float64
}

func count(ctx context.Context, file string) (counts, error) {
	p, err := ffprobe(ctx, file, "-count_packets")
	if err != nil {
		return counts{}, err
	}
	var c counts
	for _, s := range p.Streams {
		n, _ := strconv.Atoi(s.Packets)
		switch {
		case s.CodecType == "video" && s.Disposition.AttachedPic == 0 && c.video == 0:
			c.video = n
		case s.CodecType == "audio":
			c.audio = append(c.audio, n)
		case s.CodecType == "subtitle":
			c.subs++
		}
	}
	c.duration, _ = strconv.ParseFloat(p.Format.Duration, 64)
	return c, nil
}

// compare refuses a new file that lost anything. Video may be a few frames
// short: the first frames of some sources can't be decoded at all.
func (old counts) compare(new counts) error {
	if d := old.video - new.video; d < -2 || d > 5 {
		return fmt.Errorf("video frames %d -> %d", old.video, new.video)
	}
	if fmt.Sprint(old.audio) != fmt.Sprint(new.audio) {
		return fmt.Errorf("audio packets %v -> %v", old.audio, new.audio)
	}
	if old.subs != new.subs {
		return fmt.Errorf("subtitle tracks %d -> %d", old.subs, new.subs)
	}
	if math.Abs(old.duration-new.duration) > 1 {
		return fmt.Errorf("duration %.1f -> %.1f", old.duration, new.duration)
	}
	return nil
}

// verify is the gate in front of every swap.
func verify(ctx context.Context, src, out string, m Media) (vmaf float64, err error) {
	before, err := count(ctx, src)
	if err != nil {
		return 0, err
	}
	after, err := count(ctx, out)
	if err != nil {
		return 0, err
	}
	if err := before.compare(after); err != nil {
		return 0, err
	}
	// Every frame decodes.
	if err := run(ctx, "ffmpeg", "-nostdin", "-v", "error", "-xerror", "-i", "file:"+out, "-map", "0:V", "-map", "0:a?", "-f", "null", "-"); err != nil {
		return 0, fmt.Errorf("decoding the encode: %w", err)
	}
	return sampleVMAF(ctx, src, out, m)
}

// sampleVMAF scores three 10 s pieces and returns the worst.
func sampleVMAF(ctx context.Context, src, out string, m Media) (float64, error) {
	worst := 100.0
	for _, at := range []float64{0.2, 0.5, 0.8} {
		v, err := vmafAt(ctx, src, out, m, m.Duration*at)
		if err != nil {
			return 0, err
		}
		worst = min(worst, v)
	}
	return worst, nil
}

func vmafAt(ctx context.Context, src, out string, m Media, at float64) (float64, error) {
	log, err := os.CreateTemp("", "vmaf-*.json")
	if err != nil {
		return 0, err
	}
	log.Close()
	defer os.Remove(log.Name())
	model := "vmaf_v0.6.1"
	if m.class() == "2160" {
		model = "vmaf_4k_v0.6.1"
	}
	ss := strconv.FormatFloat(at, 'f', 3, 64)
	// Scored at the source's size, so a downscale is judged as it is watched.
	graph := fmt.Sprintf("[0:V:0]scale=%d:%d:flags=bicubic,format=yuv420p10le[a];[1:V:0]format=yuv420p10le[b];[a][b]libvmaf=model=version=%s:n_threads=4:log_fmt=json:log_path=%s",
		m.Width, m.Height, model, log.Name())
	if err := run(ctx, "ffmpeg", "-nostdin", "-v", "error",
		"-ss", ss, "-t", "10", "-i", "file:"+out, "-ss", ss, "-t", "10", "-i", "file:"+src,
		"-lavfi", graph, "-f", "null", "-"); err != nil {
		return 0, fmt.Errorf("vmaf: %w", err)
	}
	raw, err := os.ReadFile(log.Name())
	if err != nil {
		return 0, err
	}
	var r struct {
		Pooled struct {
			VMAF struct {
				Mean *float64 `json:"mean"`
			} `json:"vmaf"`
		} `json:"pooled_metrics"`
	}
	if err := json.Unmarshal(raw, &r); err != nil {
		return 0, fmt.Errorf("vmaf: %w", err)
	}
	if r.Pooled.VMAF.Mean == nil {
		return 0, errors.New("vmaf: no score")
	}
	return *r.Pooled.VMAF.Mean, nil
}
