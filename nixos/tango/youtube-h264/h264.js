// Runs in the page before YouTube's own scripts. Two jobs:
//
// 1. Codecs. tango's decoder (RK3576 VDPU383 on mainline rkvdec, plus our
//    AV1 patch) does H.264, HEVC and 8-bit AV1; YouTube serves no HEVC, and
//    VP9 and 10-bit AV1 would be decoded on the CPU. Say "no" to those
//    everywhere YouTube asks, so it picks 8-bit AV1 (av01.P.LLT.08) or H.264
//    (avc1). Same approach as h264ify. Needs the Chromium built with
//    use_av1_hw_decoder (nixos/_mixins/hardware/h96-max-m9/chromium-hybrid.nix).
//
// 2. Limits. YouTube's TV player probes MediaSource.isTypeSupported the way
//    Cobalt (YouTube's TV runtime) answers it, with extra parameters --
//    `width=`, `height=`, `framerate=`, `bitrate=`, `eotf=`, ... -- including
//    nonsense values (`width=99999`, `eotf=catavision`) to check the answers
//    mean something. Chromium ignores the parameters and says yes to all of
//    them, so the player concludes it can't trust the platform and caps itself
//    at 720p30 (seen 2026-12-05 even though 1080p60 avc1 was on offer). Answer
//    like a 1080p60 SDR TV instead.
(() => {
  // AV1 codec strings are av01.<profile>.<level><tier>.<bitdepth>: let only
  // profile 0 at 8 bits through.
  const blocked = (type) => {
    const s = String(type || "");
    if (/vp0?9|vp8/i.test(s)) return true;
    const av1 = s.match(/av01\.(\d+)\.\d+[MH]\.(\d+)/i);
    if (av1) return av1[1] !== "0" || av1[2] !== "08";
    return /av01|\bav1\b/i.test(s);
  };

  const MAX = { width: 1920, height: 1080, framerate: 60, bitrate: 60e6 };
  const ENUMS = {
    eotf: ["bt709"],
    cryptoblockformat: ["subsample"],
    "decode-to-texture": ["true", "false"],
    experimental: ["allowed"],
    tunnelmode: ["false"],
  };

  // `video/mp4; codecs="avc1.64002a"; width=1920; framerate=60` -> base type
  // (what Chromium understands) plus the Cobalt-style parameters.
  const split = (type) => {
    const parts = String(type).split(";").map((s) => s.trim());
    const base = [parts[0]];
    const extra = {};
    for (const p of parts.slice(1)) {
      const m = p.match(/^([\w-]+)\s*=\s*"?([^"]*)"?$/);
      if (!m || m[1].toLowerCase() === "codecs") base.push(p);
      else extra[m[1].toLowerCase()] = m[2].toLowerCase();
    }
    return { base: base.join("; "), extra };
  };

  const withinLimits = (extra) => {
    for (const [k, v] of Object.entries(extra)) {
      if (k in MAX) {
        const n = Number(v);
        if (!Number.isFinite(n) || n < 0 || n > MAX[k]) return false;
      } else if (k in ENUMS) {
        if (!ENUMS[k].includes(v)) return false;
      }
      // Anything else: let it through, as Chromium would.
    }
    return true;
  };

  for (const name of ["MediaSource", "ManagedMediaSource", "WebKitMediaSource"]) {
    const MS = window[name];
    if (MS && MS.isTypeSupported) {
      const orig = MS.isTypeSupported.bind(MS);
      MS.isTypeSupported = (type) => {
        if (blocked(type)) return false;
        const { base, extra } = split(type);
        return withinLimits(extra) && orig(base);
      };
    }
  }

  const canPlay = HTMLMediaElement.prototype.canPlayType;
  HTMLMediaElement.prototype.canPlayType = function (type) {
    return blocked(type) ? "" : canPlay.call(this, type);
  };

  const mc = navigator.mediaCapabilities;
  if (mc && mc.decodingInfo) {
    const orig = mc.decodingInfo.bind(mc);
    mc.decodingInfo = (config) =>
      blocked(config && config.video && config.video.contentType)
        ? Promise.resolve({ supported: false, smooth: false, powerEfficient: false })
        : orig(config);
  }
})();
