#!/usr/bin/env bash
# Restore a local directory or tar archive into a Kubernetes PVC using a temporary pod.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: restore-pvc.sh [-n NAMESPACE] [--context CONTEXT]
                      [--node-selector KEY=VALUE] PVC SOURCE

SOURCE is a local directory, an uncompressed tar archive, or a .tar.gz/.tgz
archive. The contents of a directory go directly into the root of the PVC.
Archive entries should be relative to that root.

Stop workloads using the PVC first. The target must be an empty filesystem
PVC. The script mounts it in a temporary Debian pod running as root, restores
the archive, then removes the pod. If pv is installed locally, it shows
transfer progress. A failed extraction can leave partial files on the PVC.

The default context and namespace come from kubectl. Use --node-selector
when the PVC must be provisioned on a particular kind of node.
EOF
}

die() {
    printf 'restore-pvc: %s\n' "$*" >&2
    exit 1
}

status() {
    printf '* %s\n' "$*" >&2
}

kubectl_cmd=(kubectl)
node_selector=''
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        -n|--namespace|--context|--node-selector)
            (($# >= 2)) && [[ -n $2 && $2 != -* ]] || die "$1 needs a value"
            case $1 in
                -n|--namespace) kubectl_cmd+=(--namespace "$2") ;;
                --context) kubectl_cmd+=(--context "$2") ;;
                --node-selector) node_selector=$2 ;;
            esac
            shift 2
            ;;
        --) shift; break ;;
        -*) die "unknown option: $1" ;;
        *) break ;;
    esac
done

if (($# != 2)); then
    usage >&2
    exit 2
fi

claim=$1
source_path=$2
if [[ $source_path != /* ]]; then
    source_path=$PWD/$source_path
fi
[[ $claim =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "invalid PVC name: $claim"
if [[ -n $node_selector && ! $node_selector =~ ^[[:alnum:]_.-]+(/[[:alnum:]_.-]+)?=[[:alnum:]_.-]*$ ]]; then
    die 'node selector must be a single KEY=VALUE pair'
fi

pod=''
temporary_archive=''
cleanup() {
    local status=$?
    if [[ -n $pod ]]; then
        status "Removing restore pod $pod and waiting for it to terminate"
        if ! "${kubectl_cmd[@]}" delete "$pod" --ignore-not-found --timeout=45s >&2; then
            printf 'restore-pvc: failed to remove %s\n' "$pod" >&2
            status=1
        fi
    fi
    if [[ -n $temporary_archive ]]; then
        status 'Removing temporary archive'
        rm -f -- "$temporary_archive"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

remote_tar=(tar)
if [[ -d $source_path ]]; then
    status "Creating temporary archive from $source_path"
    temporary_archive=$(mktemp "${TMPDIR:-/tmp}/restore-pvc.XXXXXXXX")
    COPYFILE_DISABLE=1 tar -C "$source_path" -cpf "$temporary_archive" .
    archive=$temporary_archive
elif [[ -f $source_path && -r $source_path ]]; then
    archive=$source_path
    case $archive in
        *.tar.gz|*.tgz) remote_tar+=(-z) ;;
    esac
else
    die "expected a readable directory or tar archive: $source_path"
fi
status "Checking that PVC $claim uses filesystem volume mode"
volume_mode=$("${kubectl_cmd[@]}" get pvc "$claim" -o 'jsonpath={.spec.volumeMode}')
[[ $volume_mode != Block ]] || die 'the PVC must have filesystem volume mode'

pod_template=$(cat <<EOF
{{- range .items }}
  {{- if and (ne .status.phase "Succeeded") (ne .status.phase "Failed") }}
    {{- \$name := .metadata.name }}
    {{- range .spec.volumes }}
      {{- with .persistentVolumeClaim }}
        {{- if eq .claimName "$claim" }}
          {{- println \$name }}
        {{- end }}
      {{- end }}
    {{- end }}
  {{- end }}
{{- end }}
EOF
)
status "Checking for active pods that reference PVC $claim"
mounting_pods=$("${kubectl_cmd[@]}" get pods -o "go-template=$pod_template")
[[ -z $mounting_pods ]] || die "PVC $claim is already referenced by: $mounting_pods"

status "Creating a restore pod for PVC $claim"
pod=$(
    {
        cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: pvc-restore
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 5
  automountServiceAccountToken: false
EOF
        if [[ -n $node_selector ]]; then
            printf '  nodeSelector:\n    "%s": "%s"\n' "${node_selector%%=*}" "${node_selector#*=}"
        fi
        cat <<EOF
  containers:
    - name: restore
      image: debian:bookworm-slim
      command:
        - sh
        - -c
        - |
          trap 'exit 0' TERM INT
          sleep infinity &
          wait
      securityContext:
        runAsUser: 0
      volumeMounts:
        - name: pvc
          mountPath: /restore
  volumes:
    - name: pvc
      persistentVolumeClaim:
        claimName: "$claim"
EOF
    } | "${kubectl_cmd[@]}" create -f - -o name
)
status "Waiting for $pod to be ready"
"${kubectl_cmd[@]}" wait --for=condition=Ready "$pod" --timeout=180s

status "Verifying PVC $claim is empty"
first_entry=$("${kubectl_cmd[@]}" exec "$pod" -- find /restore -mindepth 1 -maxdepth 1 -print -quit)
[[ -z $first_entry ]] || die "PVC $claim is not empty"

status "Restoring PVC $claim"
if command -v pv >/dev/null 2>&1; then
    pv -- "$archive"
else
    cat -- "$archive"
fi | "${kubectl_cmd[@]}" exec -i "$pod" -- "${remote_tar[@]}" --numeric-owner \
    --same-owner --same-permissions -xpf - -C /restore
status "Restored PVC $claim"
