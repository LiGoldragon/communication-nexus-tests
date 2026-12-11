{
  description = "The round trip of the Communication Nexus, proved against a throwaway Matrix homeserver.";
  inputs.base.url = "github:LiGoldragon/build-base";
  inputs.communication-nexus.url = "github:LiGoldragon/communication-nexus/6bc7b678b1303915cad61a5d10a58846ff9eaf8a";
  outputs =
    { self, base, communication-nexus }:
    let
      pkgs = base.lib.contexts.x86_64-linux.pkgs;
      nexus = communication-nexus.packages.x86_64-linux.default;
    in
    {
      checks.x86_64-linux.round-trip = pkgs.runCommand "communication-nexus-round-trip" {
        nativeBuildInputs = [ pkgs.matrix-tuwunel pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.diffutils pkgs.bash ];
      } ''
        bash ${./check.sh} ${nexus} ${./file-posting.sh}
        touch $out
      '';
    };
}
