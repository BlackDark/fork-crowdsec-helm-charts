#!/bin/sh
# Idempotent LAPI registration for agents with optional config PVC.
set -eu

until nc "$LAPI_HOST" "$LAPI_PORT" -z; do
  echo "waiting for lapi to start"
  sleep 5
done

PVC_PATH="${CS_LAPI_REGISTRATION_PVC_PATH:-/etc/crowdsec_data}"
PVC_ENABLED="${CS_LAPI_REGISTRATION_PVC_ENABLED:-false}"
REUSE="${CS_LAPI_REGISTRATION_REUSE:-true}"
VALIDATE="${CS_LAPI_REGISTRATION_VALIDATE:-true}"
RETRY="${CS_LAPI_REGISTRATION_RETRY:-true}"
RETRY_MAX="${CS_LAPI_REGISTRATION_RETRY_MAX:-90}"
RETRY_INTERVAL="${CS_LAPI_REGISTRATION_RETRY_INTERVAL:-10}"

register() {
  cscli lapi register --machine "$USERNAME" -u "$LAPI_URL" --token "$REGISTRATION_TOKEN"
}

persist_credentials() {
  cp /etc/crowdsec/local_api_credentials.yaml /tmp_config/local_api_credentials.yaml
  if [ "$PVC_ENABLED" = "true" ]; then
    cp /etc/crowdsec/local_api_credentials.yaml "$PVC_PATH/local_api_credentials.yaml"
  fi
}

# If this init container is killed (SIGTERM) after successfully registering but
# before the main container starts, the machine would remain in the LAPI with a
# NULL last_heartbeat. The agents_autodelete flush does not clean up NULL-heartbeat
# machines, so the next pod would be blocked by "machine already exist".
# This trap unregisters the machine on unexpected exit so the next pod can
# register cleanly. It is disabled (flag cleared) on the normal success path so
# that a healthy main container start is not affected.
_registered_not_persisted=false
_cleanup_on_interrupt() {
  if [ "$_registered_not_persisted" = "true" ]; then
    echo "Init container interrupted after registration; unregistering $USERNAME from LAPI"
    cscli -c /etc/crowdsec/config.yaml lapi unregister 2>/dev/null || true
  fi
}
trap _cleanup_on_interrupt EXIT

validate_stored_credentials() {
  valdir=/tmp/lapi-validate
  cfg=$valdir/etc/crowdsec
  command -v yq >/dev/null 2>&1 || { echo "FATAL: yq not found, cannot validate stored credentials" >&2; exit 1; }
  rm -rf "$valdir"
  mkdir -p "$cfg/hub" "$cfg/notifications"
  if [ -f "$PVC_PATH/config.yaml" ]; then
    src=$PVC_PATH
  else
    src=/staging/etc/crowdsec
  fi
  # Stage config.yaml, the credentials under test and the hub index only; the rest of
  # the config tree (hub data files) is large and irrelevant for `lapi status`.
  cp "$src/config.yaml" "$cfg/config.yaml" || { echo "FATAL: cannot stage $src/config.yaml" >&2; exit 1; }
  cp "$PVC_PATH/local_api_credentials.yaml" "$cfg/local_api_credentials.yaml" || { echo "FATAL: cannot stage stored credentials" >&2; exit 1; }
  if [ -f "$src/hub/.index.json" ]; then
    cp "$src/hub/.index.json" "$cfg/hub/.index.json"
  fi
  yq e '.config_paths and .api.client' "$cfg/config.yaml" | grep -q true \
    || { echo "FATAL: unexpected config.yaml layout in $src" >&2; exit 1; }
  # Every path in config.yaml is absolute, so without this cscli would read the image's
  # own credentials and hub index instead of the copy staged here from the PVC.
  yq e ".config_paths.config_dir = \"$cfg/\" \
    | .config_paths.hub_dir = \"$cfg/hub/\" \
    | .config_paths.index_path = \"$cfg/hub/.index.json\" \
    | .config_paths.notification_dir = \"$cfg/notifications/\" \
    | .api.client.credentials_path = \"$cfg/local_api_credentials.yaml\"" \
    -i "$cfg/config.yaml" || { echo "FATAL: cannot rewrite $cfg/config.yaml" >&2; exit 1; }
  cscli -c "$cfg/config.yaml" lapi status >/tmp/lapi-check.err 2>&1
}

if [ "$PVC_ENABLED" = "true" ] && [ "$REUSE" = "true" ] && [ -s "$PVC_PATH/local_api_credentials.yaml" ]; then
  if [ ! -f "$PVC_PATH/config.yaml" ]; then
    for f in /staging/etc/crowdsec/*; do
      base=$(basename "$f")
      [ -e "$PVC_PATH/$base" ] || cp -a "$f" "$PVC_PATH/$base"
    done
  fi
  if [ ! -f "$PVC_PATH/config.yaml" ]; then
    echo "PVC missing config.yaml; will register instead of reusing credentials"
    rm -f "$PVC_PATH/local_api_credentials.yaml"
  fi
fi

if [ "$PVC_ENABLED" = "true" ] && [ "$REUSE" = "true" ] && [ -s "$PVC_PATH/local_api_credentials.yaml" ] && [ -f "$PVC_PATH/config.yaml" ]; then
  saved_login=$(grep -E '^login:' "$PVC_PATH/local_api_credentials.yaml" | awk '{print $2}' | tail -1)
  if [ "$saved_login" != "$USERNAME" ]; then
    echo "clearing stale credentials: PVC login $saved_login != pod $USERNAME"
    rm -f "$PVC_PATH/local_api_credentials.yaml"
  elif [ "$VALIDATE" = "true" ]; then
    if ! validate_stored_credentials; then
      cat /tmp/lapi-check.err >&2 || true
      # LAPI refuses to register an existing name again, so credentials deleted by mistake
      # lock the agent out. "incorrect Username or Password" is not proof: LAPI also
      # answers it when its own database update fails.
      if ! grep -q "machine not found" /tmp/lapi-check.err; then
        echo "could not validate stored credentials for $USERNAME; keeping them" >&2
        exit 1
      fi
      echo "LAPI does not know $USERNAME; re-registering"
      rm -f "$PVC_PATH/local_api_credentials.yaml"
    else
      if [ ! -f "$PVC_PATH/config.yaml" ]; then
        echo "FATAL: config.yaml missing on PVC after init seed" >&2
        exit 1
      fi
      cp "$PVC_PATH/local_api_credentials.yaml" /tmp_config/local_api_credentials.yaml
      echo "reusing persisted LAPI credentials for $USERNAME"
      exit 0
    fi
  else
    cp "$PVC_PATH/local_api_credentials.yaml" /tmp_config/local_api_credentials.yaml
    echo "reusing persisted LAPI credentials for $USERNAME"
    exit 0
  fi
fi

if [ -e /etc/crowdsec ] && [ ! -L /etc/crowdsec ]; then
  rm -rf /etc/crowdsec
fi
ln -s /staging/etc/crowdsec /etc/crowdsec

if register 2>/tmp/register.err; then
  _registered_not_persisted=true
  persist_credentials
  _registered_not_persisted=false
  exit 0
fi

if [ "$RETRY" = "true" ] && grep -q "already exist" /tmp/register.err; then
  echo "machine $USERNAME already registered; waiting for autodelete or retrying"
  i=0
  while [ "$i" -lt "$RETRY_MAX" ]; do
    sleep "$RETRY_INTERVAL"
    i=$((i + 1))
    if [ $((i % 6)) -eq 0 ]; then
      echo "still waiting to register $USERNAME (attempt $i/$RETRY_MAX)"
    fi
    if register 2>/tmp/register.err; then
      _registered_not_persisted=true
      persist_credentials
      _registered_not_persisted=false
      exit 0
    fi
    grep -q "already exist" /tmp/register.err || { cat /tmp/register.err; exit 1; }
  done
fi

cat /tmp/register.err
exit 1
