# Arguments for nix/pkg-config-map.nix: common C libraries from the
# pinned nixpkgs. unlistedModules has the .pc files that packages ship
# but don't list in meta.pkgConfigModules.
{ pkgs }:

let
  inherit (pkgs) lib;

  listedPackages = with pkgs; [
    alsa-lib brotli bzip2 cairo curl expat fftw fftwFloat file fontconfig
    freetype gdk-pixbuf geos glew glib gobject-introspection gpgme graphene
    gtk2 gtk3 gtk4 gtksourceview3 harfbuzz hidapi hunspell icu imagemagick
    jack2 libadwaita libarchive libcap libcdio libffi libGLU libjpeg libpng
    libpq libsodium libtiff libunwind libuv libwebp libX11 libXau libXcursor
    libXext libXft libXi libXinerama libxkbcommon libxml2 libXrandr
    libXrender libXScrnSaver ncurses openblas openssl ostree pango pcre pcre2
    pcsclite pipewire poppler rabbitmq-c SDL2 SDL2_gfx SDL2_ttf sdl3 shaderc
    sqlite systemdLibs taglib vulkan-loader wayland xz z3 zeromq zlib zstd
  ];

  unlistedModules = {
    avahi = [ "avahi-client" "avahi-core" "avahi-glib" "avahi-gobject" "avahi-libevent" ];
    bluez = [ "bluez" ];
    brotli = [ "libbrotlicommon" ];
    cairo = [ "cairo-fc" "cairo-ft" "cairo" "cairo-png" "cairo-script-interpreter" "cairo-script" "cairo-tee" "cairo-xcb" "cairo-xcb-shm" "cairo-xlib" "cairo-xlib-xrender" ];
    capstone = [ "capstone" ];
    dbus = [ "dbus-1" ];
    elfutils = [ "libdebuginfod" "libdw" "libelf" ];
    enchant = [ "enchant-2" ];
    exiv2 = [ "exiv2" ];
    flac = [ "flac++" "flac" ];
    flint = [ "flint" ];
    glfw = [ "glfw3" ];
    glib = [ "gio-unix-2.0" "girepository-2.0" "glib-2.0" "gmodule-2.0" "gmodule-export-2.0" "gmodule-no-export-2.0" ];
    gmp = [ "gmp" "gmpxx" ];
    gnutls = [ "gnutls-dane" "gnutls" ];
    gobject-introspection = [ "gobject-introspection-no-export-1.0" ];
    graphicsmagick = [ "GraphicsMagick++" "GraphicsMagick" "GraphicsMagickWand" ];
    gsl = [ "gsl" ];
    gtk-layer-shell = [ "gtk-layer-shell-0" ];
    gtk2 = [ "gail" "gtk+-unix-print-2.0" ];
    gtk3 = [ "gail-3.0" "gdk-broadway-3.0" "gdk-wayland-3.0" "gtk+-broadway-3.0" "gtk+-unix-print-3.0" "gtk+-wayland-3.0" ];
    gtk4 = [ "gtk4-atspi" ];
    hdf5 = [ "hdf5_cpp" "hdf5_hl_cpp" "hdf5_hl" "hdf5" ];
    hiredis = [ "hiredis" "hiredis_ssl" ];
    imagemagick = [ "ImageMagick-7.Q16HDRI" "Magick++-7.Q16HDRI" "MagickCore-7.Q16HDRI" "MagickCore" "Magick++" "MagickWand-7.Q16HDRI" ];
    krb5 = [ "gssrpc" "kadm-client" "kadm-server" "kdb" "krb5-gssapi" "krb5" "mit-krb5-gssapi" "mit-krb5" ];
    lcms2 = [ "lcms2" ];
    leveldb = [ "leveldb" ];
    libbluray = [ "libbluray" ];
    libbpf = [ "libbpf" ];
    libdrm = [ "libdrm_amdgpu" "libdrm_etnaviv" "libdrm_freedreno" "libdrm_intel" "libdrm_nouveau" "libdrm_omap" "libdrm" "libdrm_radeon" "libdrm_tegra" "libdrm_vc4" ];
    libdvdread = [ "dvdread" ];
    libedit = [ "libedit" ];
    libevdev = [ "libevdev" ];
    libevent = [ "libevent_core" "libevent_extra" "libevent_openssl" "libevent" "libevent_pthreads" ];
    libexif = [ "libexif" ];
    libfido2 = [ "libfido2" ];
    libgcrypt = [ "libgcrypt" ];
    libgit2 = [ "libgit2" ];
    libgit2-glib = [ "libgit2-glib-1.0" ];
    libGL = [ "egl" "glesv1_cm" "glesv2" "gl" "glx" "libglvnd" "opengl" ];
    libheif = [ "libheif" ];
    libical = [ "libical-glib" "libical" ];
    libidn2 = [ "libidn2" ];
    libimobiledevice = [ "libimobiledevice-1.0" ];
    libinput = [ "libinput" ];
    libmicrohttpd = [ "libmicrohttpd" ];
    libmnl = [ "libmnl" ];
    libmpdclient = [ "libmpdclient" ];
    libnl = [ "libnl-3.0" "libnl-cli-3.0" "libnl-genl-3.0" "libnl-idiag-3.0" "libnl-nf-3.0" "libnl-route-3.0" "libnl-xfrm-3.0" ];
    libnotify = [ "libnotify" ];
    libogg = [ "ogg" ];
    libpcap = [ "libpcap" ];
    libplist = [ "libplist++-2.0" "libplist-2.0" ];
    libpulseaudio = [ "libpulse-mainloop-glib" "libpulse" "libpulse-simple" ];
    libraw = [ "libraw" "libraw_r" ];
    librsvg = [ "librsvg-2.0" ];
    libsamplerate = [ "samplerate" ];
    libseccomp = [ "libseccomp" ];
    libsecret = [ "libsecret-1" "libsecret-unstable" ];
    libsndfile = [ "sndfile" ];
    libsoup_3 = [ "libsoup-3.0" ];
    libssh2 = [ "libssh2" ];
    libusb1 = [ "libusb-1.0" ];
    libvorbis = [ "vorbisenc" "vorbisfile" "vorbis" ];
    libvpx = [ "vpx" ];
    libvterm-neovim = [ "vterm" ];
    libxcrypt = [ "libcrypt" "libxcrypt" ];
    libxslt = [ "libexslt" "libxslt" ];
    libyaml = [ "yaml-0.1" ];
    lmdb = [ "liblmdb" "lmdb" ];
    lz4 = [ "liblz4" ];
    mariadb-connector-c = [ "libmariadb" "mysqlclient" ];
    mpg123 = [ "libmpg123" "libout123" "libsyn123" ];
    ncurses = [ "tic" "ticw" "tinfo" "tinfow" ];
    netcdf = [ "netcdf" ];
    nettle = [ "hogweed" "nettle" ];
    nghttp2 = [ "libnghttp2" ];
    notcurses = [ "notcurses-core" "notcurses-ffi" "notcurses++" "notcurses" ];
    oniguruma = [ "oniguruma" ];
    openjpeg = [ "libopenjp2" ];
    openldap = [ "lber" "ldap" ];
    opus = [ "opus" ];
    poppler = [ "poppler-glib" ];
    portaudio = [ "portaudio-2.0" "portaudiocpp" ];
    proj = [ "proj" ];
    protobuf = [ "protobuf-lite" "protobuf" "upb" "utf8_range" ];
    re2 = [ "re2" ];
    readline = [ "history" "readline" ];
    rocksdb = [ "rocksdb" ];
    SDL2_image = [ "SDL2_image" ];
    SDL2_mixer = [ "SDL2_mixer" ];
    secp256k1 = [ "libsecp256k1" ];
    snappy = [ "snappy" ];
    speex = [ "speex" ];
    tpm2-tss = [ "tss2-esys" "tss2-fapi" "tss2-mu" "tss2-policy" "tss2-rc" "tss2-sys" "tss2-tcti-cmd" "tss2-tcti-device" "tss2-tcti-i2c-helper" "tss2-tctildr" "tss2-tcti-libtpms" "tss2-tcti-mssim" "tss2-tcti-pcap" "tss2-tcti-spidev" "tss2-tcti-spi-helper" "tss2-tcti-swtpm" ];
    tre = [ "tre" ];
    tree-sitter = [ "tree-sitter" ];
    unixODBC = [ "odbccr" "odbcinst" "odbc" ];
    vte = [ "vte-2.91" ];
  };
in
{
  inherit pkgs;
  packages = listedPackages;
  additions = lib.listToAttrs (lib.concatLists (lib.mapAttrsToList
    (attribute: modules: map (module: lib.nameValuePair module pkgs.${attribute}) modules)
    unlistedModules));
  libraries = lib.unique (listedPackages ++ map (attribute: pkgs.${attribute}) (lib.attrNames unlistedModules));
}
