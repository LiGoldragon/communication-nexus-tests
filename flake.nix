{
  description = "The round trip of the Communication Nexus, proved against a throwaway Matrix homeserver.";
  inputs.base.url = "github:LiGoldragon/build-base";
  inputs.communication-nexus.url = "github:LiGoldragon/communication-nexus/92e347184d00a92d659c5c1fe3a43a706ec6e8ff";
  inputs.communication-nexus-047.url = "github:LiGoldragon/communication-nexus/6bc7b678b1303915cad61a5d10a58846ff9eaf8a";
  inputs.communication-nexus-051.url = "github:LiGoldragon/communication-nexus/7ae57d377de3e9433d7d76588c639af541efc634";
  inputs.communication-nexus-083.url = "github:LiGoldragon/communication-nexus/3a6138f6865c36cad6f5adcc96b3f2660f06aa9f";
  inputs.communication-nexus-084.url = "github:LiGoldragon/communication-nexus/b0f042a550cd79d02aef60b28f82e3c41994acd7";
  inputs.communication-nexus-090.url = "github:LiGoldragon/communication-nexus/9ed35d98072975d370f50a1056e673d5ae7eb0d2";
  inputs.communication-nexus-091.url = "github:LiGoldragon/communication-nexus/3b3eb3b437969cdeea0ca44df0e82b77bcad075d";
  inputs.communication-nexus-xizd.url = "github:LiGoldragon/communication-nexus/1ce5236e310005b175afc665bc3d156805c63c74";
  inputs.communication-nexus-mint.url = "github:LiGoldragon/communication-nexus/6088c59baa0b71dd7dfc94eb1fb69c2cc1a5608f";
  inputs.communication-nexus-unknown.url = "github:LiGoldragon/communication-nexus/a4caab09d906c70c8365ca73454fc174b6a54f52";
  inputs.communication-nexus-pictures.url = "github:LiGoldragon/communication-nexus/1c138df22a63e42b9826a3198e5d478a9395796e";
  outputs =
    {
      self,
      base,
      communication-nexus,
      communication-nexus-047,
      communication-nexus-051,
      communication-nexus-083,
      communication-nexus-084,
      communication-nexus-090,
      communication-nexus-091,
      communication-nexus-xizd,
      communication-nexus-mint,
      communication-nexus-unknown,
      communication-nexus-pictures,
    }:
    let
      pkgs = base.lib.contexts.x86_64-linux.pkgs;
      nexus = communication-nexus.packages.x86_64-linux.default;
    in
    {
      checks.x86_64-linux.picture-ingress =
        assert communication-nexus-pictures.rev == "1c138df22a63e42b9826a3198e5d478a9395796e";
        pkgs.runCommand "communication-picture-ingress" { } ''
          ${pkgs.python3}/bin/python3 -B ${./.}/picture-ingress.py \
            ${communication-nexus-pictures.packages.x86_64-linux.default} \
            ${communication-nexus-unknown.packages.x86_64-linux.default} \
            ${pkgs.bash}/bin/bash ${pkgs.coreutils}/bin/env ${pkgs.openssl}/bin/openssl
          touch "$out"
        '';
      checks.x86_64-linux.public-unknown =
        assert communication-nexus-mint.rev == "6088c59baa0b71dd7dfc94eb1fb69c2cc1a5608f";
        assert communication-nexus-unknown.rev == "a4caab09d906c70c8365ca73454fc174b6a54f52";
        pkgs.runCommand "communication-public-unknown" {
          nativeBuildInputs = [ pkgs.bash pkgs.coreutils ];
        } ''
          ${pkgs.python3}/bin/python3 -B ${./.}/public-unknown.py \
            ${communication-nexus-unknown.packages.x86_64-linux.default} \
            ${communication-nexus-mint.packages.x86_64-linux.default} \
            ${pkgs.bash}/bin/bash ${pkgs.coreutils}/bin/env
          touch "$out"
        '';
      checks.x86_64-linux.mint-tuwunel =
        assert communication-nexus-xizd.rev == "1ce5236e310005b175afc665bc3d156805c63c74";
        assert communication-nexus-mint.rev == "6088c59baa0b71dd7dfc94eb1fb69c2cc1a5608f";
        pkgs.runCommand "communication-mint-tuwunel" {
          nativeBuildInputs = [ pkgs.matrix-tuwunel pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.bash ];
        } ''
          candidate=${communication-nexus-mint.packages.x86_64-linux.default}
          incumbent=${communication-nexus-xizd.packages.x86_64-linux.default}
          bash ${./mint-tuwunel.sh} "$candidate" "$incumbent"
          touch "$out"
        '';
      checks.x86_64-linux.xizd-reconciliation =
        assert communication-nexus-091.rev == "3b3eb3b437969cdeea0ca44df0e82b77bcad075d";
        assert communication-nexus-xizd.rev == "1ce5236e310005b175afc665bc3d156805c63c74";
        pkgs.runCommand "communication-xizd-reconciliation" {
          nativeBuildInputs = [ pkgs.matrix-tuwunel pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.bash pkgs.b3sum ];
        } ''
          candidate=${communication-nexus-xizd.packages.x86_64-linux.default}
          incumbent=${communication-nexus-091.packages.x86_64-linux.default}
          bash ${./xizd-reconciliation.sh} "$candidate" "$incumbent" before
          bash ${./xizd-reconciliation.sh} "$candidate" "$incumbent" after
          touch "$out"
        '';
      checks.x86_64-linux.checkpoint-restore = pkgs.runCommand "communication-checkpoint-restore" { nativeBuildInputs = [ pkgs.python3 ]; } ''
        bash ${./checkpoint-restore.sh} ${nexus} 0.4.7:${communication-nexus-047.packages.x86_64-linux.default} 0.5.1:${communication-nexus-051.packages.x86_64-linux.default}
        touch $out
      '';
      checks.x86_64-linux.matrix-wire = pkgs.runCommand "communication-matrix-wire" { } ''
        ${pkgs.python3}/bin/python3 ${./matrix-wire.py} ${nexus}/bin/communication-matrix
        touch $out
      '';
      checks.x86_64-linux.round-trip = pkgs.runCommand "communication-nexus-round-trip" {
        nativeBuildInputs = [ pkgs.matrix-tuwunel pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.diffutils pkgs.bash pkgs.python3 ];
        CODEX_REFERENCE_ADAPTER = ./codex-first-reference.py;
      } ''
        bash ${./check.sh} ${nexus} ${./file-posting.sh} ${./references.sh} ${./reference-mcp-regression.sh}
        touch $out
      '';
      checks.x86_64-linux.ds89-tuwunel =
        assert communication-nexus-083.rev == "3a6138f6865c36cad6f5adcc96b3f2660f06aa9f";
        assert communication-nexus-084.rev == "b0f042a550cd79d02aef60b28f82e3c41994acd7";
        pkgs.runCommand "communication-ds89-tuwunel" {
          nativeBuildInputs = [ pkgs.matrix-tuwunel pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.bash ];
        } ''
          bash ${./ds89-tuwunel.sh} ${communication-nexus-084.packages.x86_64-linux.default} ${communication-nexus-083.packages.x86_64-linux.default}
          touch "$out"
        '';
      checks.x86_64-linux.gcsm-tuwunel =
        assert communication-nexus-084.rev == "b0f042a550cd79d02aef60b28f82e3c41994acd7";
        assert communication-nexus-090.rev == "9ed35d98072975d370f50a1056e673d5ae7eb0d2";
        pkgs.runCommand "communication-gcsm-tuwunel" {
          nativeBuildInputs = [ pkgs.matrix-tuwunel pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.bash ];
        } ''
          bash ${./gcsm-tuwunel.sh} ${communication-nexus-090.packages.x86_64-linux.default} ${communication-nexus-084.packages.x86_64-linux.default}
          touch "$out"
        '';
      checks.x86_64-linux.rwtd-held-inbox =
        assert communication-nexus-090.rev == "9ed35d98072975d370f50a1056e673d5ae7eb0d2";
        assert communication-nexus-091.rev == "3b3eb3b437969cdeea0ca44df0e82b77bcad075d";
        pkgs.runCommand "communication-rwtd-held-inbox" {
          nativeBuildInputs = [ pkgs.matrix-tuwunel pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.bash ];
        } ''
          bash ${./rwtd-held-inbox.sh} ${communication-nexus-091.packages.x86_64-linux.default} ${communication-nexus-090.packages.x86_64-linux.default}
          touch "$out"
        '';
    };
}
