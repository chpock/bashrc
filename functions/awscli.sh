#!/bin/bash

_has aws || return

# In environments that are not in AWS EC2, requests to metadata must be disabled.
# Requests to http://169.254.169.254/ are completely useless there and can cause
# significant delays in requests to the AWS API, as they time out. Let's disable
# them if we have curl and don't have aws. We cannot rely only on the aws check,
# as this check depends on curl, and it is possible that this check returned FALSE
# when curl does not exist, even if the environment is on AWS EC2.
if _has curl && _isnot aws; then
    AWS_EC2_METADATA_DISABLED=true
    export AWS_EC2_METADATA_DISABLED
fi

aws() {
    local AWS_BROWSER_BIN="$IAM_HOME/tools/bin/aws_browser"
    # Execute in subshell to suppress trace messages in this function, but leave
    # the default trace status in the original shell instance.
    # Also, this allows to define temporary environment variable BROWSER. 
    (
        { set +x; } 2>/dev/null
        _maybe_local "aws"
        if [ -e "$AWS_BROWSER_BIN" ]; then
            BROWSER="$AWS_BROWSER_BIN"
            export BROWSER
        fi
        if [ "$_AWS_ON_LOCALSTACK" = 1 ]; then
            AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=${DEFAULT_REGION:-${AWS_DEFAULT_REGION:-eu-west-1}} \
                command aws --endpoint-url=http://"${LOCALSTACK_HOST:-localhost}":4566 "$@"
        else
            command aws "$@"
        fi
    )
}

,aws() {
    case "$1" in
    on)
        _env_set _AWS_PS1_STATUS_ENABLED="1"
        ;;
    off)
        _env_unset _AWS_PS1_STATUS_ENABLED
        ;;
    local)
        _env_set _AWS_ON_LOCALSTACK="1"
        ;;
    remote)
        _env_unset _AWS_ON_LOCALSTACK
        ;;
    role)
        # one-liner:
        # export ROLE=arn:aws:iam::<AWS ACCOUNT>:role/<AWS ROLE> && unset AWS_ACCESS_KEY_ID && unset AWS_SECRET_ACCESS_KEY && unset AWS_SESSION_TOKEN && set -- $(SESS_NAME=$(hostname -s); set -x; aws sts assume-role --role-arn "$ROLE" --role-session-name $SESS_NAME --output text --query '[Credentials.AccessKeyId,Credentials.SecretAccessKey,Credentials.SessionToken]') && unset ROLE && export AWS_ACCESS_KEY_ID="$1" && export AWS_SECRET_ACCESS_KEY="$2" && export AWS_SESSION_TOKEN="$3" && export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-1}" && set --
        if [ -z "$2" ]; then
            echo "Usage: ,aws role <role ARN>"
            echo
            echo "Example: ,aws role arn:aws:iam::<AWS ACCOUNT>:role/<AWS ROLE>"
            return 1
        fi
        echo "Assume role: $2"
        if [ -n "$AWS_SESSION_TOKEN" ]; then
            _env_unset AWS_SESSION_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
        fi
        # Disable: Quote this to prevent word splitting. [SC2046]
        # shellcheck disable=SC2046
        set -- $(set -x; aws sts assume-role --role-arn "$2" --role-session-name "$(hostname -s)" \
            --output text --query '[Credentials.AccessKeyId,Credentials.SecretAccessKey,Credentials.SessionToken]')
        _env_set AWS_ACCESS_KEY_ID="$1" AWS_SECRET_ACCESS_KEY="$2" AWS_SESSION_TOKEN="$3" AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-1}"
        echo "Role assumption: ok"
        ;;
    region)
        local __AWS_REGION="$AWS_DEFAULT_REGION"
        if [ -n "$AWS_PROFILE" ] && [ -z "$__AWS_REGION" ]; then
            if [ -n "$2" ]; then
                aws configure set region "$2" --profile "$AWS_PROFILE"
                aws configure set default.region "$2" --profile "$AWS_PROFILE"
            fi
            __AWS_REGION="$(aws configure list 2>/dev/null | awk '$1 == "region" { print $2 }')"
            [ "$__AWS_REGION" != "<not" ] || __AWS_REGION=""
        else
            if [ -n "$2" ]; then
                __AWS_REGION="$2"
                _env_set AWS_DEFAULT_REGION="$__AWS_REGION"
            fi
        fi
        if [ -z "$__AWS_REGION" ]; then
            echo "Current AWS default region is not defined."
        else
            echo "Current AWS default region: $__AWS_REGION"
        fi
        ;;
    eks-update-kubeconfig)
        if [ -z "$2" ]; then
            echo "Error: EKS cluster name not specified"
            return 1
        fi
        # We will change $KUBECONFIG (see the comment below). In this case, we
        # will patch the name of the cluster/user. With the new update,
        # the information will not be replaced, but added. This will result
        # in a broken $KUBECONFIG. We have no other option but to delete
        # the old configuration. This will prevent the use of multiple contexts
        # and the ability to switch between them. However, this is not
        # a critical functionality, and it is easier to simply update
        # the $KUBECONFIG for the other cluster to switch between them.
        local BASE_KUBECONFIG_PATH="$_KUBECONFIG_BASE/eks"
        mkdir -p "$BASE_KUBECONFIG_PATH"
        _env_set KUBECONFIG="$BASE_KUBECONFIG_PATH/$2"
        rm -f "$KUBECONFIG"
        (set -x; aws eks update-kubeconfig --name "$2" --alias "eks/$2")
        # By default, aws eks update-kubeconfig uses cluster ARN as context name,
        # cluster name, user name. However, this string is too long and makes
        # the k9s UI look ugly. It is possible to correct context name/user name
        # using --alias/--user-alias parameters, but there is no option to
        # correct cluster name (see: https://github.com/aws/aws-cli/issues/8195)
        # Cluster name is the crucial parameter. K9s displays column size
        # according to it. Thus, here we have a hack to shorten the cluster
        # name by sed.
        sed -i 's#arn:aws:\(eks\):[^:]*:[0-9]*:cluster\(/.*\)#\1\2#' "$KUBECONFIG"
        ;;
    eks-tunnel)
        if [ -z "$2" ]; then
            echo "Usage: $0 $1 <user>@<bastion host>"
            return 1
        fi
        local EKS_NAME EKS_HOST
        EKS_NAME="$(kubectl config view --minify -o jsonpath='{.clusters[].name}')"
        if [ -n "$EKS_NAME" ]; then
            echo "EKS name: $EKS_NAME"
        else
            echo "Error: could not get EKS name"
            return
        fi
        EKS_HOST="$(kubectl config view --minify -o jsonpath='{.clusters[].cluster.server}')"
        # strip https://
        EKS_HOST="${EKS_HOST##*/}"
        if [ -n "$EKS_HOST" ]; then
            echo "EKS host: $EKS_HOST"
        else
            echo "Error: could not get EKS host"
            return
        fi
        _info "Patch /etc/hosts ..."
        echo "127.0.0.1 $EKS_HOST" | sudo tee -a /etc/hosts > /dev/null
        _info "Allow /usr/bin/ssh to bind system ports ..."
        sudo setcap 'CAP_NET_BIND_SERVICE=+ep' /usr/bin/ssh
        _info "Start tunnel ..."
        (set -x; ssh -o ControlMaster=no -N -L "443:${EKS_HOST}:443" "$2")
        echo
        _info "Deny /usr/bin/ssh to bind system ports ..."
        sudo setcap -r /usr/bin/ssh
        _info "Unpatch /etc/hosts ..."
        local TMP_FILE
        TMP_FILE="$(mktemp)"
        grep -vF "$EKS_HOST" /etc/hosts > "$TMP_FILE"
        cat "$TMP_FILE" | sudo tee /etc/hosts > /dev/null
        rm -f "$TMP_FILE"
        ;;
    ecr-auth-docker|ecr-auth-helm)
        local REGION
        local ECR_HOST
        local ACCOUNT
        local LOGIN_TARGET
        [ "$1" = "ecr-auth-docker" ] && LOGIN_TARGET="docker" || LOGIN_TARGET="helm registry"
        if [ -z "$2" ]; then
            if [ -z "$AWS_DEFAULT_REGION" ]; then
                echo "Error: the default AWS region is not configured"
                return 1
            fi
            REGION="$AWS_DEFAULT_REGION"
            if ! ACCOUNT="$(command aws sts get-caller-identity --query Account --output text 2>&1)"; then
                # Trim possible leading spaces
                ACCOUNT=${ACCOUNT#"${ACCOUNT%%[![:space:]]*}"}
                echo "Error retrieving AWS account: $ACCOUNT"
                return 1
            fi
            ECR_HOST="${ACCOUNT}.dkr.ecr.${REGION}.amazonaws.com"
        else
            ECR_HOST="$2"
            REGION="$(echo "$ECR_HOST" | cut -d. -f4)"
        fi
        (set -x; aws ecr get-login-password --region "$REGION" | command $LOGIN_TARGET login --username AWS --password-stdin "$ECR_HOST")
        ;;
    eks-describe-addon-versions)
        if [ -z "$2" ]; then
            echo "Usage: $0 $1 <kubernetes version>"
            return 1
        fi
        local KUBE_VERSION="$2"
        aws eks describe-addon-versions \
            --kubernetes-version "$KUBE_VERSION" \
            --output json |
            jq -r '
            (["ADDON", "DEFAULT_VERSION"] | @tsv),
            (
                [
                .addons[]
                | .addonName as $name
                | .addonVersions[]
                | select(
                    any(.compatibilities[];
                        .clusterVersion == "'"$KUBE_VERSION"'" and .defaultVersion == true
                    )
                    )
                | [$name, .addonVersion]
                ]
                | sort_by(.[0] | ascii_downcase)
                | .[]
                | @tsv
            )
            ' |
            column -t -s $'\t'
        ;;
    unset-environment-variables)
        _env_unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_DEFAULT_REGION AWS_PROFILE AWS_PROFILE_INACTIVE
        ;;
    profile)
        if [ "$2" = "-" ]; then
            _env_unset AWS_PROFILE AWS_PROFILE_INACTIVE
        elif [ -n "$2" ]; then
            [ -z "$AWS_ACCESS_KEY_ID" ] && _env_set AWS_PROFILE="$2" || AWS_PROFILE_INACTIVE="$2"
        fi
        if [ -n "$AWS_PROFILE" ]; then
            echo "Active AWS profile: $AWS_PROFILE"
        elif [ -n "$AWS_PROFILE" ]; then
            echo "Inactive AWS profile: $AWS_PROFILE_INACTIVE"
        else
            echo "There is no active/inactive profile"
        fi
        ;;
    update-profile)
        if [ -z "$AWS_PROFILE_INACTIVE" ]; then
            echo "Error: there is no inactive profile"
            return 1
        fi
        aws configure set aws_access_key_id "$AWS_ACCESS_KEY_ID" --profile "$AWS_PROFILE_INACTIVE"
        aws configure set aws_secret_access_key "$AWS_SECRET_ACCESS_KEY" --profile "$AWS_PROFILE_INACTIVE"
        aws configure set aws_session_token "$AWS_SESSION_TOKEN" --profile "$AWS_PROFILE_INACTIVE"
        _env_set AWS_PROFILE="$AWS_PROFILE_INACTIVE"
        _env_unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE_INACTIVE
        ;;
    set-browser)
        local AWS_BROWSER_BIN="$IAM_HOME/tools/bin/aws_browser"
        if [ "$2" = "-" ]; then
            rm -f "$AWS_BROWSER_BIN"
        elif [ -n "$2" ]; then
            shift
            printf '%s\nexec %s"$@"' '#!/bin/sh' "$(printf '%q ' "$@")" > "$AWS_BROWSER_BIN"
        fi
        if [ -e "$AWS_BROWSER_BIN" ]; then
            local AWS_BROWSER_STR
            AWS_BROWSER_STR="$(tail -n 1 "$AWS_BROWSER_BIN")"
            # strip: exec
            AWS_BROWSER_STR="${AWS_BROWSER_STR#* }"
            # strip: "$@"
            AWS_BROWSER_STR="${AWS_BROWSER_STR% *}"
            echo "Browser for AWS SSO login: $AWS_BROWSER_STR"
        else
            echo "No custom browser defined for AWS SSO login."
        fi
        ;;
    ec2-send-ssh-public-key)
        shift
        if [ $# != 2 ]; then
            _err "wrong # args. Expected args are: <instance id> <username>" >&2
            return 1
        fi
        (set -x; aws ec2-instance-connect send-ssh-public-key \
            --instance-id "$1" \
            --instance-os-user "$2" \
            --ssh-public-key "$SSH_PUB_KEY" \
                --no-cli-pager)
        ;;
    *)
        echo "Unknown command: '$1'"
        return 1
        ;;
    esac
}

__,aws() {

    if [ "$1" = "--install-completion" ]; then
        complete -F __,aws ,aws
        return
    fi

    local RESULT
    # These regions have been generate using the following oneliner:
    # aws ssm get-parameters-by-path --path /aws/service/global-infrastructure/regions --query 'Parameters[*].Value' --output text | tr '\n' ' ' | sed -r -e 's/\s+/ /g' -e 's/\s+$//'
    local AWS_AVAILABLE_REGIONS="ap-northeast-1 ap-southeast-5 ap-southeast-7 eu-central-1 eu-north-1 me-south-1 sa-east-1 us-gov-east-1 us-gov-west-1 us-west-1 ap-northeast-2 ap-northeast-3 ap-south-1 ap-southeast-3 cn-north-1 eu-south-1 eu-west-1 eu-west-3 il-central-1 us-east-2 af-south-1 ap-east-1 ap-south-2 ap-southeast-1 ap-southeast-2 ca-west-1 cn-northwest-1 eu-central-2 me-central-1 us-west-2 ap-southeast-4 ca-central-1 eu-south-2 eu-west-2 mx-central-1 us-east-1"

    local CUR="${COMP_WORDS[COMP_CWORD]}"
    COMPREPLY=()

    if [ "$COMP_CWORD" -eq 1 ]; then
        # Disable: Prefer mapfile or read -a to split command output (or quote to avoid splitting). [SC2207]
        # shellcheck disable=SC2207
        COMPREPLY=($(compgen -W "on off local remote role region eks-update-kubeconfig ecr-auth-docker ecr-auth-helm unset-environment-variables profile update-profile eks-tunnel set-browser eks-describe-addon-versions ec2-send-ssh-public-key" -- "$CUR"))
        return
    fi

    local CMD="${COMP_WORDS[1]}"

    case "$CMD" in
    region)
        if [ "$COMP_CWORD" -eq 2 ]; then
            # Disable: Prefer mapfile or read -a to split command output (or quote to avoid splitting). [SC2207]
            # shellcheck disable=SC2207
            COMPREPLY=($(compgen -W "$AWS_AVAILABLE_REGIONS" -- "$CUR"))
            return
        fi
        ;;
    eks-update-kubeconfig)
        if [ "$COMP_CWORD" -eq 2 ]; then
            if ! RESULT="$(aws eks list-clusters --query 'clusters' --output text 2>&1)"; then
                # Trim possible leading spaces
                RESULT=${RESULT#"${RESULT%%[![:space:]]*}"}
                printf '\nError: %s' "$RESULT"
                COMPREPLY=('~=~=~=~=~=~' '=~=~=~=~=~=')
                return
            elif [ -z "$RESULT" ]; then
                RESULT="There are no EKS clusters in the selected AWS region."
                printf '\nError: %s' "$RESULT"
                COMPREPLY=('~=~=~=~=~=~' '=~=~=~=~=~=')
                return
            fi
            # Disable: Prefer mapfile or read -a to split command output (or quote to avoid splitting). [SC2207]
            # shellcheck disable=SC2207
            COMPREPLY=($(compgen -W "$RESULT" -- "$CUR"))
            return
        fi
        ;;
    eks-tunnel)
        if [ "$COMP_CWORD" -eq 2 ]; then
            printf '\nEnter the bastion connection information in the format <user>@<bastion host>'
            COMPREPLY=('~=~=~=~=~=~' '=~=~=~=~=~=')
            return
        fi
        ;;
    ecr-auth-docker)
        if [ "$COMP_CWORD" -eq 2 ]; then
            printf '\nEnter the ECR host name here or leave it blank for automatic detection.'
            COMPREPLY=('~=~=~=~=~=~' '=~=~=~=~=~=')
            return
        fi
        ;;
    profile)
        if [ "$COMP_CWORD" -eq 2 ]; then
            # Disable: Prefer mapfile or read -a to split command output (or quote to avoid splitting). [SC2207]
            # shellcheck disable=SC2207
            COMPREPLY=($(compgen -W "$(aws configure list-profiles)" -- "$CUR"))
            return
        fi
        ;;
    eks-describe-addon-versions)
        if [ "$COMP_CWORD" -eq 2 ]; then
            # Disable: Prefer mapfile or read -a to split command output (or quote to avoid splitting). [SC2207]
            # shellcheck disable=SC2207
            COMPREPLY=($(compgen -W "$(
                aws eks describe-cluster-versions \
                    --query 'clusterVersions[].clusterVersion' \
                    --output text \
                    | tr '\t' '\n' \
                    | sort -V
            )" -- "$CUR"))
            return
        fi
        ;;
    ec2-send-ssh-public-key)
        if [ "$COMP_CWORD" -eq 2 ]; then
            local AWS_INSTANCE_IDS row id
            local -a rows=()
            # shellcheck disable=SC2016
            AWS_INSTANCE_IDS=$(
                aws ec2 describe-instances \
                    --query 'Reservations[].Instances[].[InstanceId,Tags[?Key==`Name`]|[0].Value]' \
                    --output text
            ) || return 1
            while IFS= read -r row; do
                id=${row%%$'\t'*}
                if [[ "$id" == "$CUR"* ]]; then
                    COMPREPLY+=("$id")
                    rows+=("$row")
                fi
            done <<< "$AWS_INSTANCE_IDS"
            if [ "${#COMPREPLY[@]}" -gt 1 ]; then
                COMPREPLY=("${rows[@]}")
            fi
        elif [ "$COMP_CWORD" -eq 3 ]; then
            # Disable: Prefer mapfile or read -a to split command output (or quote to avoid splitting). [SC2207]
            # shellcheck disable=SC2207
            COMPREPLY=($(compgen -W "ec2-user ubuntu" -- "$CUR")) || :
        fi
        # Don't use the default completion here. Return in any case.
        return 0
        ;;
    esac

    compopt -o default
    return

}

__,aws --install-completion

if _has aws_completer; then
    complete -C "$(command -v aws_completer)" aws
elif [ -x "/usr/local/aws/bin/aws_completer" ]; then
    complete -C '/usr/local/aws/bin/aws_completer' aws
fi

