# Pinned upstream sources for the H96 MAX M9 (RK3576) board support.
#
# Everything here is the exact set gregordinary/boot2deb validated on this board:
# boot2deb's own tree for the board DTS and the Wi-Fi driver's local patches, the
# patch repo at the commit recipes/h96-max-m9/forky.lock records, and radxa's
# aic8800 packaging repo at the commit that lock records. Bump them together, from
# a newer forky.lock, rather than one at a time.
#
# Licensing: boot2deb is GPL-3.0; the kernel and U-Boot patches are GPL-2.0-only.
# The AIC8800 firmware blobs in radxa's repo carry no stated license -- fine on our
# own box, but don't push a closure containing them to a public cache.
{ fetchFromGitHub }:
{
  boot2deb = fetchFromGitHub {
    owner = "gregordinary";
    repo = "boot2deb";
    rev = "a64304914ff7ecfe8f7f4a0eee52af414d239491";
    hash = "sha256-Ix3U2aeBdskiQR6rPdJpmSKjGIbcxB9I2mx8zcn2Yvc=";
  };

  patches = fetchFromGitHub {
    owner = "gregordinary";
    repo = "patches";
    rev = "b1b8d2babd007a2224b7ef423a675d754e94c0b5";
    hash = "sha256-CgYhkkJ/mlAMGAwo13mmBmLpaZaKNaavWlpKXT59yJI=";
  };

  aic8800 = fetchFromGitHub {
    owner = "radxa-pkg";
    repo = "aic8800";
    rev = "5562c254b0231be34588dc608ec28c4f1d613285";
    hash = "sha256-juWN93Ob0wdiB2wwB1v5Vv7j7Y9JvhS8BP0qDL9l9pk=";
  };
}
