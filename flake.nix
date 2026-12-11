{
  description = "The round trip of the Communication Nexus, proved against a throwaway Matrix homeserver.";
  inputs.base.url = "github:LiGoldragon/build-base";
  inputs.communication-nexus.url = "github:LiGoldragon/communication-nexus/92e347184d00a92d659c5c1fe3a43a706ec6e8ff";
  inputs.communication-nexus-047.url = "github:LiGoldragon/communication-nexus/6bc7b678b1303915cad61a5d10a58846ff9eaf8a";
  inputs.communication-nexus-051.url = "github:LiGoldragon/communication-nexus/7ae57d377de3e9433d7d76588c639af541efc634";
  outputs =
    { self, base, communication-nexus, communication-nexus-047, communication-nexus-051 }:
    let
      pkgs = base.lib.contexts.x86_64-linux.pkgs;
      nexus = communication-nexus.packages.x86_64-linux.default;
    in
    {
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
    };
}
