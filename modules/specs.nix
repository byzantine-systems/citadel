# The Quint spec of Root's restart policy, command fence and slots
# (specs/root). quint-spec is its gate, quint-verify the bounded model check,
# and quint-traces the ITF corpus the C, Erlang and Python models replay.
# nixpkgs' quint bundles Apalache and the Rust evaluator, so nothing is fetched.
{
  perSystem =
    { pkgs, config, ... }:
    let
      spec = pkgs.lib.fileset.toSource {
        root = ../specs/root;
        fileset = pkgs.lib.fileset.unions [
          (pkgs.lib.fileset.fileFilter (file: file.hasExt "qnt") ../specs/root)
          ../specs/root/plants.json
        ];
      };
      # A writable copy, since quint writes beside the spec it runs.
      inSpec = ''
        export HOME=$TMPDIR
        cp -r ${spec} spec
        chmod -R u+w spec
        cd spec
      '';
      # Random walks from a fixed seed, plus each `run` test that starts at
      # Boot, so the rare paths (quarantine then reclaim, a bad ABI) are in
      # the corpus every time. Quint stamps each file with the time it was
      # written, which is dropped so two runs compare, and each variable loses
      # its module prefix, so both kinds read alike.
      normalise = ''
        del(."#meta".timestamp, ."#meta".description)
        | .vars |= map(sub("^[^:]*::root::"; ""))
        | .states |= map(with_entries(.key |= sub("^[^:]*::root::"; "")))
      '';
      generateTraces = dir: ''
        mkdir -p ${dir}/raw ${dir}/itf
        quint run root_small.qnt --main root_small --mbt --seed 0x5eed \
          --max-samples 64 --n-traces 64 --max-steps 60 \
          --out-itf "${dir}/raw/trace_{seq}.itf.json" > ${dir}/run.log
        quint test root_test.qnt --main root_test \
          --out-itf "${dir}/raw/test_{test}.itf.json" > ${dir}/test.log
        for f in ${dir}/raw/*.itf.json; do
          if jq -e '[.states[0] // {} | to_entries[]
                     | select(.key | endswith("::root::last")) | .value.tag] == ["Boot"]' \
               "$f" > /dev/null; then
            jq -S '${normalise}' "$f" > ${dir}/itf/$(basename "$f")
          fi
        done
      '';
    in
    {
      packages.quint-traces =
        pkgs.runCommand "chrysopolis-quint-traces"
          {
            nativeBuildInputs = [
              pkgs.quint
              pkgs.jq
            ];
          }
          ''
            ${inSpec}
            ${generateTraces "$TMPDIR/first"}
            ${generateTraces "$TMPDIR/second"}
            diff -r $TMPDIR/first/itf $TMPDIR/second/itf
            count=$(ls $TMPDIR/first/itf | wc -l)
            # 64 walks and every run test but constantsTest, which has no state.
            [ "$count" -eq $((64 + $(grep -c '^  run [a-zA-Z]*Test' root_test.qnt) - 1)) ]
            mkdir -p $out
            cp $TMPDIR/first/itf/*.itf.json $out/
            printf 'quint-traces 1\ncount %s\n' "$count" > $out/manifest.txt
          '';

      # The corpus as the lines tests/host's replay reads, since the host
      # suites have no JSON reader. Converted twice so a conversion that
      # depends on anything but its input fails here.
      packages.quint-root-lines =
        pkgs.runCommand "chrysopolis-quint-root-lines"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            python3 ${../nix/itf-to-root-lines.py} ${config.packages.quint-traces} $TMPDIR/first
            python3 ${../nix/itf-to-root-lines.py} ${config.packages.quint-traces} $TMPDIR/second
            diff -r $TMPDIR/first $TMPDIR/second
            cp -r $TMPDIR/first $out
          '';

      checks.quint-spec =
        pkgs.runCommand "chrysopolis-quint-spec"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            ${inSpec}
            python3 ${../nix/check-quint-spec.py} ${pkgs.lib.getExe pkgs.quint} . 10000 100 7
            touch $out
          '';

      # Apalache explores every execution up to the bound, where quint-spec
      # samples. Each further step costs several times the one before.
      checks.quint-verify =
        pkgs.runCommand "chrysopolis-quint-verify"
          {
            nativeBuildInputs = [ pkgs.quint ];
          }
          ''
            ${inSpec}
            quint verify root_small.qnt --main root_small --invariant safety --max-steps 3 \
              | tee $TMPDIR/verify.log
            grep -q '\[ok\] No violation found' $TMPDIR/verify.log
            touch $out
          '';
    };
}
