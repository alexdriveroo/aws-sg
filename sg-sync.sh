#!/bin/bash


EC2_INSTANCE_ID="i-04035189d832212a8"
GIT_REPO_PATH="."

YAML_TEMPLATE="security-group.yaml"
SSH_PORT="22"
HTTP_PORT="80"
SSH_CIDR="0.0.0.0/0"
CLOUDFLARE_URL="https://www.cloudflare.com/ips-v4"

SECURITY_GROUP_ID=""
AWS_REGION=""

LOG() {
    echo "$(date +'%Y-%m-%d %H:%M:%S') - $1"
}

GET_HOME_IP() {
    HOME_IP=$(curl -s https://ipinfo.io/ip)
    if [[ -z "$HOME_IP" ]]; then
        LOG "ERROR: Failed to retrieve home IP address. Exiting." >&2
        exit 1
    fi
    HOME_CIDR="${HOME_IP}/32"
    echo "$HOME_CIDR"
}

GET_CLOUDFLARE_IPS() {
    CLOUDFLARE_RANGES=$(curl -s $CLOUDFLARE_URL)
    if [[ $? -ne 0 ]]; then
        LOG "ERROR: Failed to retrieve Cloudflare ranges. Exiting." >&2
        exit 1
    fi
    echo "$CLOUDFLARE_RANGES"
}

GET_DYNAMIC_AWS_VARS() {
    LOG "Dynamically determining AWS region and Security Group ID..."

    REGION=$(aws ec2 describe-instances --instance-ids "$EC2_INSTANCE_ID" \
        --query 'Reservations[0].Instances[0].Placement.AvailabilityZone' \
        --output text 2>/dev/null | sed 's/.$//')
    
    if [[ -z "$REGION" ]]; then
        LOG "ERROR: Failed to determine region. Check EC2_INSTANCE_ID and AWS CLI configuration." >&2
        exit 1
    fi
    export AWS_REGION=$REGION
    LOG "Region detected: $AWS_REGION"

    SG_ID=$(aws ec2 describe-instances --instance-ids "$EC2_INSTANCE_ID" --region "$AWS_REGION" \
        --query 'Reservations[0].Instances[0].SecurityGroups[0].GroupId' \
        --output text 2>/dev/null)

    if [[ -z "$SG_ID" ]]; then
        LOG "ERROR: Failed to determine Security Group ID. Check permissions and EC2_INSTANCE_ID." >&2
        exit 1
    fi

    export SECURITY_GROUP_ID=$SG_ID
    LOG "Security Group ID detected: $SECURITY_GROUP_ID"
}

GET_CURRENT_HTTP_RULES() {
    aws ec2 describe-security-groups \
        --group-ids "$SECURITY_GROUP_ID" \
        --region "$AWS_REGION" \
        --query "SecurityGroups[0].IpPermissions[?ToPort==\`$HTTP_PORT\`].IpRanges[].CidrIp" \
        --output text 2>/dev/null
}

SYNC_SG_RULES() {
    local CURRENT_CIDRS=($(GET_CURRENT_HTTP_RULES))
    local CIDRS_TO_REVOKE=()
    local CIDRS_TO_AUTHORIZE=()
    
    for CURRENT_CIDR in "${CURRENT_CIDRS[@]}"; do
        if ! grep -q "^${CURRENT_CIDR}$" <<< "$TARGET_HTTP_CIDRS_STRING"; then
            CIDRS_TO_REVOKE+=("$CURRENT_CIDR")
        fi
    done

    for TARGET_CIDR in "${TARGET_HTTP_CIDRS[@]}"; do
        if ! [[ " ${CURRENT_CIDRS[@]} " =~ " ${TARGET_CIDR} " ]]; then
            CIDRS_TO_AUTHORIZE+=("$TARGET_CIDR")
        fi
    done

    if [ ${#CIDRS_TO_REVOKE[@]} -gt 0 ]; then
        LOG "PLANNED REMOVALS (HTTP $HTTP_PORT): ${CIDRS_TO_REVOKE[*]}"
        for CIDR in "${CIDRS_TO_REVOKE[@]}"; do
            LOG "Revoking $CIDR..."
            aws ec2 revoke-security-group-ingress \
                --group-id "$SECURITY_GROUP_ID" \
                --region "$AWS_REGION" \
                --protocol tcp \
                --port "$HTTP_PORT" \
                --cidr "$CIDR" || LOG "Warning: Failed to revoke $CIDR. May be already removed or permission error."
        done
    else
        LOG "No stale HTTP CIDRs to revoke."
    fi

    if [ ${#CIDRS_TO_AUTHORIZE[@]} -gt 0 ]; then
        LOG "PLANNED ADDITIONS (HTTP $HTTP_PORT): ${CIDRS_TO_AUTHORIZE[*]}"
        for CIDR in "${CIDRS_TO_AUTHORIZE[@]}"; do
            LOG "Authorizing $CIDR..."
            aws ec2 authorize-security-group-ingress \
                --group-id "$SECURITY_GROUP_ID" \
                --region "$AWS_REGION" \
                --protocol tcp \
                --port "$HTTP_PORT" \
                --cidr "$CIDR" || LOG "Warning: Failed to authorize $CIDR. May already exist or permission error."
        done
    else
        LOG "No new HTTP CIDRs to authorize."
    fi

    local SSH_RULE=$(aws ec2 describe-security-groups \
        --group-ids "$SECURITY_GROUP_ID" \
        --region "$AWS_REGION" \
        --query "SecurityGroups[0].IpPermissions[?ToPort==\`$SSH_PORT\`&&CidrIp==\`$SSH_CIDR\`]" \
        --output text 2>/dev/null)
    
    if [[ -z "$SSH_RULE" ]]; then
        LOG "SSH ($SSH_PORT/$SSH_CIDR) rule is missing. Adding it."
        aws ec2 authorize-security-group-ingress \
            --group-id "$SECURITY_GROUP_ID" \
            --region "$AWS_REGION" \
            --protocol tcp \
            --port "$SSH_PORT" \
            --cidr "$SSH_CIDR"
    else
        LOG "SSH ($SSH_PORT/$SSH_CIDR) rule is present (unchanged)."
    fi

    FINAL_RULE_COUNT=$(GET_CURRENT_HTTP_RULES | wc -l)
    LOG "FINAL SG HTTP rule count: $FINAL_RULE_COUNT"
}


UPDATE_YAML_AND_PUSH() {
    LOG "Updating YAML template..."
    
    YQ_CIDRS=""
    for CIDR in "${TARGET_HTTP_CIDRS[@]}"; do
        YQ_CIDRS+=\'"$CIDR"\'","
    done
    YQ_CIDRS="[${YQ_CIDRS%,}]" 

    yq e ".rules.http = ${YQ_CIDRS} | .rules.ssh = [\"$SSH_CIDR\"]" "$YAML_TEMPLATE" > "${YAML_TEMPLATE}.tmp"
    if [ $? -ne 0 ]; then
        LOG "ERROR: Failed to update YAML using yq. Check yq installation (v4+)." >&2
        exit 1
    fi
    mv "${YAML_TEMPLATE}.tmp" "$YAML_TEMPLATE"
    LOG "YAML template successfully updated."


    LOG "Performing Git operations..."
    cd "$GIT_REPO_PATH" || { LOG "ERROR: Failed to navigate to Git repository: $GIT_REPO_PATH" >&2; exit 1; }

    git pull --rebase
    git add "$YAML_TEMPLATE"
    
    if git diff --cached --exit-code; then
        LOG "Git: No changes to commit. Repository is up to date."
    else
        COMMIT_MSG="[Automated] Sync EC2 SG HTTP rules: Added home IP and ${#CLOUDFLARE_ARRAY[@]} Cloudflare ranges."
        git commit -m "$COMMIT_MSG"
        git push
        LOG "Git: Updated YAML committed and pushed to repository."
    fi
}

MAIN() {
    echo "--- DEVOPS TASK START: EC2 SG AND REPO SYNC ---"
    
    GET_DYNAMIC_AWS_VARS
    
    HOME_CIDR=$(GET_HOME_IP)
    LOG "Detected home IP: ${HOME_CIDR}"

    CLOUDFLARE_IPS_STRING=$(GET_CLOUDFLARE_IPS)
    
    IFS=$'\n' read -r -d '' -a CLOUDFLARE_ARRAY <<< "$CLOUDFLARE_IPS_STRING"
    LOG "Number of Cloudflare ranges detected: ${#CLOUDFLARE_ARRAY[@]}"

    TARGET_HTTP_CIDRS=()
    TARGET_HTTP_CIDRS+=("$HOME_CIDR")
    TARGET_HTTP_CIDRS+=("${CLOUDFLARE_ARRAY[@]}")

    TARGET_HTTP_CIDRS_STRING=$(printf "%s\n" "${TARGET_HTTP_CIDRS[@]}" | sort -u)
    
    TARGET_HTTP_CIDRS=()
    while IFS= read -r LINE; do
        if [[ -n "$LINE" ]]; then
            TARGET_HTTP_CIDRS+=("$LINE")
        fi
    done <<< "$TARGET_HTTP_CIDRS_STRING"

    SYNC_SG_RULES

    UPDATE_YAML_AND_PUSH

    echo "--- TASK SUCCESSFULLY COMPLETED. ---"
    LOG "Perform functional test: curl -I http://2bcloud.io from your local machine."
}

MAIN
