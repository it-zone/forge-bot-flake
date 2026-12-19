{
  lib,
  rustPlatform,
  cmake,
  openssl,
  perl,
  pkg-config,
  src,
  doCheck ? false,
}:

let
  cargoToml = lib.importTOML "${src}/Cargo.toml";
in
rustPlatform.buildRustPackage {
  pname = cargoToml.package.name;
  version = cargoToml.package.version;

  inherit src;

  cargoLock.lockFile = "${src}/Cargo.lock";

  # `mkdir` instead of `/bin/mkdir`: the executor creates workspace
  # directories by spawning it, and NixOS has no /bin/mkdir.
  patches = [ ../patches/mkdir-path.patch ];

  # The test suite spawns agents and touches the host; keep it opt-in.
  inherit doCheck;

  nativeBuildInputs = [
    cmake
    perl
    pkg-config
  ];
  buildInputs = [ openssl ];

  # The cargo setup hook exports AWS_LC_SYS_USE_SYSTEM=1 and expects the
  # nixpkgs aws-lc package; override it after the hook so aws-lc-sys builds
  # its bundled AWS-LC from source instead (openssl-sys still uses OpenSSL).
  preBuild = ''
    export AWS_LC_SYS_USE_SYSTEM=0
  '';

  meta = {
    description = cargoToml.package.description;
    homepage = cargoToml.package.homepage;
    mainProgram = "forge-bot";
    platforms = lib.platforms.linux;
  };
}
