# recast

Shrinks the media library on romeo. HolyArrs imports a release as it is; recast
encodes it to AV1 (SVT-AV1, CPU), checks the result and swaps it in under the
same name. While qBittorrent still seeds the original it stays visible in Silo
as a second version under `originals/`. Once the seed policy is met the torrent,
its data and that second version are deleted.

- `seed.go`: when a torrent may go. `tags.go`: what Silo's tags mean.
- `swap.go`: the only code that changes names in the library. It never writes
  to an existing file: a library file is usually a hardlink to seeding data.
- `media.go`: what is skipped, the encode, and the checks before a swap.
- `daemon.go`: one round (look, decide, delete) and the encode loop.
- `recast status CONFIG` shows the queue and every torrent that would go.

Options: `modules/nixos/recast.nix`. Tests: `go test` (needs an ffmpeg with
SVT-AV1 and libvmaf) and `nix build .#recast-test`.
