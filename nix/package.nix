{ pkgs, inputs, system, ... }:
let
  # Pull ruby version from dotfile
  ruby = (inputs.bob-ruby.lib.packageFromRubyVersionFile {
    inherit system;
    file = ../.ruby-version;
  }).override {
    docSupport = true;
    parallelBuild = true;
  };

  # bundix probes rubygems for precompiled platform variants and records them
  # regardless of the Gemfile's force_ruby_platform. ffi's x86_64-linux binary
  # gem ships ABIs only up to 4.0, so drop its targets and let ruby-nix build
  # the plain ruby-platform gem from source.
  gemset = builtins.mapAttrs
    (name: spec:
      if name == "ffi" then spec // { targets = [ ]; } else spec
    )
    (import ../gemset.nix);

  # If you want to override gem build config, see
  # https://github.com/NixOS/nixpkgs/blob/master/pkgs/development/ruby-modules/gem-config/default.nix
  gemConfig = { };

  # Manage bundler dependencies through nix
  # init gemset.nix with: `bundix -l` (pkgs.bundix, provided by the dev shell)
  rubyNix = inputs.ruby-nix.lib pkgs;
  railsEnv = rubyNix {
    inherit gemset ruby;
    name = "telegram-dogbot";
    gemConfig = pkgs.defaultGemConfig // gemConfig;
  };
in
pkgs.stdenv.mkDerivation {
  name = "telegram-dogbot";
  src = ../.;

  buildInputs = [ railsEnv.env ruby ];
  buildPhase = ''
    export RAILS_ENV=production
  '';

  installPhase = ''
    mkdir -p $out

    # Rails boot process wants these to exist
    mkdir -p $out/tmp/{cache,pids,sockets}

    cp -r . $out
  '';

  # Pass through the env/ruby so the shell can inherit them easily
  passthru = {
    inherit (railsEnv) env;
    inherit ruby;
  };
}
