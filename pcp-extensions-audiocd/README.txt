extensions piCorePlayer for AudioCD https://github.com/nas963/lyrion-cd-plugin 
Author : melomane13
Date   : 2026/12/02

TARGET
  Architecture : aarch64 (64-bit Raspberry Pi only)
  piCorePlayer : 16.1
  NOT compatible with armv6 / armv7.

CONTENT
  libcdio, libcdio-paranoia, libmusicbrainz, cyanrip 0.9.3

  cyanrip 0.9.3 was patched to build against ffmpeg 4.x ( used in picoreplayer 16.1) 
  (patch file not included)

DEPENDENCIES (downloaded automatically from the official repository)
  neon, libxml2, curl,
  libavcodec, libavfilter, libavformat, libavutil,
  libswresample, libswscale,
  flac,
  cdrom-6.12.67-pcpCore-v8 (kernel module, tied to kernel 6.12.67)

  IMPORTANT: this build needs ffmpeg 4.x (libav*.so.58). Use the
  unsuffixed extensions above. Do NOT use libavcodec6 or libavcodec7.
  On another kernel, install the matching module:
    tce-load -wi "cdrom-$(uname -r).tcz"
  and remove the cdrom line from cyanrip.tcz.dep.

INSTALLATION
  tar xzf share-cdrip-aarch64-tc16.1.tar.gz
  cp share-cdrip/*.tcz* /etc/sysconfig/tcedir/optional/
  tce-load -wi cyanrip
  echo cyanrip.tcz >> /etc/sysconfig/tcedir/onboot.lst
  filetool.sh -b

TEST
  cyanrip -V
  ldd /usr/local/bin/cyanrip | grep "not found"   (must print nothing)

NOTE FOR SCRIPTS AND PLUGINS
  In cyanrip 0.9.2 and later, -Q ejects the disc. -E now forces CD
  deemphasis (in 0.9.0, -E was eject).

LICENSES AND SOURCES (check each project for its exact license)
  libcdio           https://github.com/libcdio/libcdio
  libcdio-paranoia  https://github.com/libcdio/libcdio-paranoia
  libmusicbrainz    https://github.com/metabrainz/libmusicbrainz
  cyanrip           https://github.com/cyanreg/cyanrip

Provided as is, without any warranty.
