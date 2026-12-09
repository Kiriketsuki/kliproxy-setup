# Adds the kliproxy command: one entry point for the scripts of this kit.
# Source this file from ~/.zshrc. Example: kliproxy status, kliproxy login.
#
# Settings, all optional:
#   KLIPROXY_DIR   Directory of the kit. Default: the parent directory of this file.

: "${KLIPROXY_DIR:=${${(%):-%x}:A:h:h}}"

function kliproxy {
  local sub="$1"
  (( $# )) && shift
  case "$sub" in
    status|doctor|login|logout|verify|backup|deploy|reroute|logs|client-setup)
      "$KLIPROXY_DIR/$sub.sh" "$@" ;;
    watch) watch -n "${1:-60}" "$KLIPROXY_DIR/status.sh" ;;
    cd)    cd "$KLIPROXY_DIR" ;;
    ""|help|-h|--help)
      print "usage: kliproxy <command> [args]"
      print "  status        Show the state of each seat"
      print "  doctor        Check the hub, each pool and each seat. Exit 1 on a failure"
      print "  watch [sec]   Run status again each 60 seconds, or each [sec]"
      print "  login         Sign accounts in"
      print "  logout        Remove an account from a pool, or --disable / --enable its seat"
      print "  verify        Check each pool through the tailnet"
      print "  reroute       Restart the work proxy and router"
      print "  logs [c] [n]  Follow a hub container log. Default: router, 50 lines"
      print "  backup        Write an encrypted archive of the hub state"
      print "  deploy        Deploy the hub to the host"
      print "  client-setup  Fetch the keys and write the URLs"
      print "  cd            Go to the kit directory" ;;
    *)
      print -u2 "kliproxy: unknown command '$sub'. Run 'kliproxy help'."
      return 1 ;;
  esac
}

function _kliproxy {
  (( CURRENT == 2 )) && _values 'kliproxy command' \
    status doctor watch login logout verify reroute logs backup deploy client-setup cd help
}
(( $+functions[compdef] )) && compdef _kliproxy kliproxy
