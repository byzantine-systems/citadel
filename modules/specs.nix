# The Quint spec of Root's restart policy, command fence and slots
# (specs/root), of the pool request path (specs/pool) and of which workload
# each slot is for (specs/fleet). quint-spec, quint-pool-spec and
# quint-fleet-spec are their gates, quint-verify the bounded model check,
# quint-traces, quint-pool-traces and quint-fleet-traces the ITF corpora the
# C, Erlang and Python models replay.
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
      pool = pkgs.lib.fileset.toSource {
        root = ../specs;
        fileset = pkgs.lib.fileset.unions [
          (pkgs.lib.fileset.fileFilter (file: file.hasExt "qnt") ../specs/pool)
          ../specs/pool/plants.json
          (pkgs.lib.fileset.fileFilter (file: file.hasExt "qnt") ../specs/vendor)
          ../specs/vendor/choreo/LICENSE
        ];
      };
      fleet = pkgs.lib.fileset.toSource {
        root = ../specs;
        fileset = pkgs.lib.fileset.unions [
          (pkgs.lib.fileset.fileFilter (file: file.hasExt "qnt") ../specs/fleet)
          ../specs/fleet/plants.json
          (pkgs.lib.fileset.fileFilter (file: file.hasExt "qnt") ../specs/vendor)
          ../specs/vendor/choreo/LICENSE
        ];
      };
      inPool = ''
        export HOME=$TMPDIR
        cp -r ${pool} specs
        chmod -R u+w specs
        cd specs/pool
      '';
      # Walks from a fixed seed plus every run test of pool_test.qnt, named so
      # that the library's own tests, which the import brings along, stay out.
      poolTraces = dir: ''
        mkdir -p ${dir}/raw ${dir}/itf
        quint run pool.qnt --main pool --mbt --seed 0x5eed \
          --max-samples 64 --n-traces 64 --max-steps 60 \
          --out-itf "${dir}/raw/trace_{seq}.itf.json" > ${dir}/run.log
        quint test pool_test.qnt --main pool_test \
          --match "^($(grep -o '^  run [a-zA-Z]*Test' pool_test.qnt | cut -d' ' -f4 | paste -sd'|'))$" \
          --out-itf "${dir}/raw/test_{test}.itf.json" > ${dir}/test.log
        for f in ${dir}/raw/*.itf.json; do
          jq -S 'del(."#meta".timestamp, ."#meta".description)
                 | .vars |= map(sub("^pool::"; ""))
                 | .states |= map(with_entries(.key |= sub("^pool::"; "")))' \
            "$f" > ${dir}/itf/$(basename "$f")
        done
      '';
      inFleet = ''
        export HOME=$TMPDIR
        cp -r ${fleet} specs
        chmod -R u+w specs
        cd specs/fleet
      '';
      # As poolTraces. Three run tests start from a random walk, so the tests
      # take the walks' seed and one sample each.
      fleetTraces = dir: ''
        mkdir -p ${dir}/raw ${dir}/itf
        quint run fleet.qnt --main fleet --mbt --seed 0x5eed \
          --max-samples 64 --n-traces 64 --max-steps 60 \
          --out-itf "${dir}/raw/trace_{seq}.itf.json" > ${dir}/run.log
        quint test fleet_test.qnt --main fleet_test --seed 0x5eed --max-samples 1 \
          --match "^($(grep -o '^  run [a-zA-Z]*Test' fleet_test.qnt | cut -d' ' -f4 | paste -sd'|'))$" \
          --out-itf "${dir}/raw/test_{test}.itf.json" > ${dir}/test.log
        for f in ${dir}/raw/*.itf.json; do
          jq -S 'del(."#meta".timestamp, ."#meta".description)' "$f" > ${dir}/itf/$(basename "$f")
        done
      '';
      # The converters with the ITF reader they share.
      converters = pkgs.lib.fileset.toSource {
        root = ../nix;
        fileset = pkgs.lib.fileset.unions [
          ../nix/itf.py
          ../nix/itf-to-root-lines.py
        ];
      };
      # Converted twice so a conversion that depends on anything but its input
      # fails here.
      toLines =
        name: script: traces:
        pkgs.runCommand "chrysopolis-${name}"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            python3 ${converters}/${script} ${traces} $TMPDIR/first
            python3 ${converters}/${script} ${traces} $TMPDIR/second
            diff -r $TMPDIR/first $TMPDIR/second
            cp -r $TMPDIR/first $out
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
      # suites have no JSON reader.
      packages.quint-root-lines =
        toLines "quint-root-lines" "itf-to-root-lines.py"
          config.packages.quint-traces;

      checks.quint-spec =
        pkgs.runCommand "chrysopolis-quint-spec"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            ${inSpec}
            python3 ${../nix/check-quint-spec.py} ${pkgs.lib.getExe pkgs.quint} . \
              root.qnt root_small.qnt root_small root_test.qnt 10000 100 7
            touch $out
          '';

      # The pool's request path (specs/pool), a Choreo machine. It imports the
      # vendored library from specs/vendor, so the copy keeps both side by side.
      packages.quint-pool-traces =
        pkgs.runCommand "chrysopolis-quint-pool-traces"
          {
            nativeBuildInputs = [
              pkgs.quint
              pkgs.jq
            ];
          }
          ''
            ${inPool}
            ${poolTraces "$TMPDIR/first"}
            ${poolTraces "$TMPDIR/second"}
            diff -r $TMPDIR/first/itf $TMPDIR/second/itf
            count=$(ls $TMPDIR/first/itf | wc -l)
            [ "$count" -eq $((64 + $(grep -c '^  run [a-zA-Z]*Test' pool_test.qnt))) ]
            mkdir -p $out
            cp $TMPDIR/first/itf/*.itf.json $out/
            printf 'quint-pool-traces 1\ncount %s\n' "$count" > $out/manifest.txt
          '';

      checks.quint-pool-spec =
        pkgs.runCommand "chrysopolis-quint-pool-spec"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            ${inPool}
            python3 ${../nix/check-quint-spec.py} ${pkgs.lib.getExe pkgs.quint} . \
              pool.qnt pool.qnt pool pool_test.qnt 10000 100 7
            touch $out
          '';

      # Which workload each slot is for (specs/fleet), for prop_fleet_quint.
      packages.quint-fleet-traces =
        pkgs.runCommand "chrysopolis-quint-fleet-traces"
          {
            nativeBuildInputs = [
              pkgs.quint
              pkgs.jq
            ];
          }
          ''
            ${inFleet}
            ${fleetTraces "$TMPDIR/first"}
            ${fleetTraces "$TMPDIR/second"}
            diff -r $TMPDIR/first/itf $TMPDIR/second/itf
            count=$(ls $TMPDIR/first/itf | wc -l)
            [ "$count" -eq $((64 + $(grep -c '^  run [a-zA-Z]*Test' fleet_test.qnt))) ]
            mkdir -p $out
            cp $TMPDIR/first/itf/*.itf.json $out/
            printf 'quint-fleet-traces 1\ncount %s\n' "$count" > $out/manifest.txt
          '';

      checks.quint-fleet-spec =
        pkgs.runCommand "chrysopolis-quint-fleet-spec"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            ${inFleet}
            python3 ${../nix/check-quint-spec.py} ${pkgs.lib.getExe pkgs.quint} . \
              fleet.qnt fleet.qnt fleet fleet_test.qnt 10000 100 7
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
