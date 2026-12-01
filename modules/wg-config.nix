# Bash snippet that parses a wg-quick style config file. Shared by the
# namespace setup script and the tunnel script, so both read the config the
# same way without writing the stripped config (and its private key) to disk.
#
# Sets:
#   WG_CONFIG    config with wg-quick only settings stripped, for `wg setconf`
#   ADDRESSES    Address entries
#   DNS_SERVERS  DNS entries that are IP addresses
#   DNS_SEARCH   DNS entries that are search domains
#   MTU          MTU, empty when unset
#
# Each script only uses some of these, so it must exclude SC2034.
configFile: ''
  WG_CONFIG=""
  ADDRESSES=()
  DNS_SERVERS=()
  DNS_SEARCH=()
  MTU=""
  interface_section=0
  shopt -s nocasematch extglob
  while IFS= read -r line || [[ -n $line ]]; do
    stripped="''${line%%#*}"
    key="''${stripped%%=*}"
    key="''${key##*([[:space:]])}"; key="''${key%%*([[:space:]])}"
    value="''${stripped#*=}"
    value="''${value##*([[:space:]])}"; value="''${value%%*([[:space:]])}"

    [[ $key == \[*\] ]] && interface_section=0
    [[ $key == "[Interface]" ]] && interface_section=1

    # Strip wg-quick settings from [Interface] section
    if (( interface_section )); then
      # shellcheck disable=SC2206
      case "$key" in
        Address) ADDRESSES+=( ''${value//,/ } ); continue ;;
        MTU) MTU="$value"; continue ;;
        DNS)
          for v in ''${value//,/ }; do
            [[ $v =~ (^[0-9.]+$)|(^.*:.*$) ]] && DNS_SERVERS+=( "$v" ) || DNS_SEARCH+=( "$v" )
          done
          continue
          ;;
        Table|PreUp|PreDown|PostUp|PostDown|SaveConfig)
          # Strip these settings but don't store them
          continue
          ;;
      esac
    fi

    WG_CONFIG+="$line"$'\n'
  done < "${configFile}"
  shopt -u nocasematch extglob
''
