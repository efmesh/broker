# Sourced by the Docker test runners (run from the repo root). mk_test_acl <file> writes the broker ACL used in
# tests = the real config/acl, plus TEST-ONLY lines:
#   - observer: reads msh/# (counts what the broker accepted; never in production)
#   - the test camp login camp-sherwood and its gateway ids. Camp blocks are deployment data, so config/acl ships
#     none (no server ever carries an example login); each camp login is bound to its own gateway node ids
#     (review M3). !ca000001 is the camp's "own" gateway; the suites also run many fake camp gateways under this
#     one login, so their ids are bound here too. Ids NOT listed (e.g. !ca0000ff, any !gw...) stay refused, which
#     acl_test.sh checks.
mk_test_acl(){
  { cat config/acl
    printf '\n# TEST ONLY\nuser observer\ntopic read msh/#\n'
    printf '\n# TEST ONLY: the camp-sherwood test login, bound to its (fake) gateway ids\nuser camp-sherwood\n'
    ids="ca000001 ca000002 ca000003 ca000004 ca000005 ca000006 ca443001 ca443002 ca443003 ca885001"
    for p in sg cg cp; do k=1; while [ $k -le 70 ]; do ids="$ids $(printf '%s%06d' $p $k)"; k=$((k+1)); done; done
    for id in $ids; do for c in MediumFast forest-chat Weather; do printf 'topic write msh/EFT/2/e/%s/!%s\n' "$c" "$id"; done; done
  } > "$1"
}

# mk_test_passwd <file>: the 8883 login list for tests = config/passwd + the test-only observer login
# (test/passwd-observer; its password is in the gitignored test/.observer.pw). The observer is never in
# config/passwd (review L7): production has no account it doesn't use.
mk_test_passwd(){ cat config/passwd test/passwd-observer > "$1"; chmod 644 "$1"; }
