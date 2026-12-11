{
  description = "The round trip of the Communication Nexus, proved against a throwaway Matrix homeserver.";
  inputs.base.url = "github:LiGoldragon/build-base";
  inputs.communication-nexus.url = "github:LiGoldragon/communication-nexus/7ae57d377de3e9433d7d76588c639af541efc634";
  outputs =
    { self, base, communication-nexus }:
    let
      pkgs = base.lib.contexts.x86_64-linux.pkgs;
      nexus = communication-nexus.packages.x86_64-linux.default;
    in
    {
      checks.x86_64-linux.matrix-wire = pkgs.runCommand "communication-matrix-wire" { } ''
        ${pkgs.python3}/bin/python3 ${./matrix-wire.py} ${nexus}/bin/communication-matrix
        touch $out
      '';
      checks.x86_64-linux.round-trip = pkgs.runCommand "communication-nexus-round-trip" {
        nativeBuildInputs = [ pkgs.matrix-tuwunel pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.diffutils pkgs.bash ];
      } ''
        bash ${./check.sh} ${nexus} ${./file-posting.sh}
        touch $out
      '';
    };
}
