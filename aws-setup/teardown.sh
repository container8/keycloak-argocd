#!/usr/bin/env bash

set -eo pipefail  # Exit on error and pipe failures

export ACCOUNT_ID=$(aws sts get-caller-identity --query "Account" --output text)
export REGION=$(aws configure get region)

# Configuration

EKS_ROLE_NAME=EKSClusterRole
NODE_ROLE_NAME=EKSNodeGroupRole
EBS_CSI_ROLE_NAME=AmazonEKS_EBS_CSI_DriverRole
VPC_STACK_NAME=keycloak-eks-vpc-stack
CLUSTER_NAME=keycloak-cluster
NODEGROUP_NAME=keycloak-workers

echo "Starting teardown process..."

# Function to check if resource exists
check_resource_exists() {
    local resource_type=$1
    local resource_name=$2
    
    # Temporarily disable exit on error for this function
    set +e
    
    case $resource_type in
        "cluster")
            aws eks describe-cluster --name "$resource_name" &>/dev/null
            ;;
        "nodegroup")
            aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$resource_name" &>/dev/null
            ;;
        "stack")
            aws cloudformation describe-stacks --stack-name "$resource_name" &>/dev/null
            ;;
        "role")
            aws iam get-role --role-name "$resource_name" &>/dev/null
            ;;
        "addon")
            aws eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name "$resource_name" &>/dev/null
            ;;
    esac
    local result=$?
    
    # Re-enable exit on error
    set -e
    
    return $result
}

# Function to delete IAM role completely (detach all policies and delete inline policies)
delete_iam_role() {
    local role_name=$1
    
    if ! check_resource_exists "role" "${role_name}"; then
        echo "Role ${role_name} not found, skipping..."
        return 0
    fi
    
    echo "Cleaning up role ${role_name}..."
    
    # Temporarily disable exit on error for cleanup operations
    set +e
    
    # Detach all managed policies
    echo "  Detaching managed policies..."
    MANAGED_POLICIES=$(aws iam list-attached-role-policies --role-name "${role_name}" --query "AttachedPolicies[].PolicyArn" --output text 2>/dev/null || echo "")
    if [ -n "$MANAGED_POLICIES" ]; then
        for policy_arn in $MANAGED_POLICIES; do
            echo "    Detaching policy: ${policy_arn}"
            aws iam detach-role-policy --role-name "${role_name}" --policy-arn "${policy_arn}" 2>/dev/null || true
        done
    fi
    
    # Delete all inline policies
    echo "  Deleting inline policies..."
    INLINE_POLICIES=$(aws iam list-role-policies --role-name "${role_name}" --query "PolicyNames[]" --output text 2>/dev/null || echo "")
    if [ -n "$INLINE_POLICIES" ]; then
        for policy_name in $INLINE_POLICIES; do
            echo "    Deleting inline policy: ${policy_name}"
            aws iam delete-role-policy --role-name "${role_name}" --policy-name "${policy_name}" 2>/dev/null || true
        done
    fi
    
    # Re-enable exit on error
    set -e
    
    # Delete the role itself
    echo "  Deleting role ${role_name}..."
    aws iam delete-role --role-name "${role_name}" || {
        echo "  Warning: Failed to delete role ${role_name}. It may still have dependencies."
        return 1
    }
    
    echo "  Successfully deleted role ${role_name}"
    return 0
}

# Get OIDC Provider info before deleting cluster (needed for cleanup)
OIDC_PROVIDER=""
if check_resource_exists "cluster" "${CLUSTER_NAME}"; then
    echo "Retrieving OIDC provider information..."
    OIDC_PROVIDER=$(aws eks describe-cluster --name ${CLUSTER_NAME} --query "cluster.identity.oidc.issuer" --output text 2>/dev/null | sed -e "s/^https:\/\///" || echo "")
fi

# Delete EBS CSI Addon (must be done before cluster deletion, requires cluster to exist)
if check_resource_exists "cluster" "${CLUSTER_NAME}" && check_resource_exists "addon" "aws-ebs-csi-driver"; then
    echo "Deleting EBS CSI addon..."
    aws eks delete-addon --cluster-name ${CLUSTER_NAME} --addon-name aws-ebs-csi-driver || true
    echo "Waiting for EBS CSI addon deletion to complete..."
    aws eks wait addon-deleted --cluster-name ${CLUSTER_NAME} --addon-name aws-ebs-csi-driver || true
fi

# Delete Node Group
if check_resource_exists "nodegroup" "${NODEGROUP_NAME}"; then
    echo "Deleting node group ${NODEGROUP_NAME}..."
    aws eks delete-nodegroup --cluster-name ${CLUSTER_NAME} --nodegroup-name ${NODEGROUP_NAME} || true
    echo "Waiting for node group deletion to complete..."
    aws eks wait nodegroup-deleted --cluster-name ${CLUSTER_NAME} --nodegroup-name ${NODEGROUP_NAME} || true
else
    echo "Node group ${NODEGROUP_NAME} not found, skipping..."
fi

# Delete Cluster
if check_resource_exists "cluster" "${CLUSTER_NAME}"; then
    echo "Deleting EKS cluster ${CLUSTER_NAME}..."
    aws eks delete-cluster --name ${CLUSTER_NAME} || true
    echo "Waiting for cluster deletion to complete..."
    aws eks wait cluster-deleted --name ${CLUSTER_NAME} || true
else
    echo "Cluster ${CLUSTER_NAME} not found, skipping..."
fi

# Delete OIDC Provider (created for EBS CSI)
if [ -n "$OIDC_PROVIDER" ]; then
    OIDC_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${OIDC_PROVIDER}"
    OIDC_EXISTS=$(aws iam list-open-id-connect-providers --query "OpenIDConnectProviderList[?Arn=='${OIDC_ARN}'].Arn" --output text 2>/dev/null || echo "")
    if [ -n "$OIDC_EXISTS" ] && echo "$OIDC_EXISTS" | grep -q "${OIDC_ARN}"; then
        echo "Deleting OIDC provider ${OIDC_PROVIDER}..."
        aws iam delete-open-id-connect-provider --open-id-connect-provider-arn ${OIDC_ARN} || true
    fi
fi

# Delete CloudFormation Stack (must be done after cluster is deleted)
if check_resource_exists "stack" "${VPC_STACK_NAME}"; then
    echo "Deleting CloudFormation stack ${VPC_STACK_NAME}..."
    aws cloudformation delete-stack --stack-name ${VPC_STACK_NAME} || true
    
    # Wait for stack deletion with timeout handling
    echo "Waiting for stack deletion to complete..."
    set +e
    aws cloudformation wait stack-delete-complete --stack-name ${VPC_STACK_NAME} 2>&1
    WAIT_RESULT=$?
    set -e
    
    if [ $WAIT_RESULT -ne 0 ]; then
        # Check stack status
        STACK_STATUS=$(aws cloudformation describe-stacks --stack-name ${VPC_STACK_NAME} --query "Stacks[0].StackStatus" --output text 2>/dev/null || echo "NOT_FOUND")
        if [ "$STACK_STATUS" != "NOT_FOUND" ]; then
            echo "Warning: Stack deletion failed or is still in progress. Status: ${STACK_STATUS}"
            echo "You may need to manually delete the stack or resolve dependencies."
        fi
    fi
else
    echo "Stack ${VPC_STACK_NAME} not found, skipping..."
fi

# Delete EBS CSI IAM Role
delete_iam_role "${EBS_CSI_ROLE_NAME}"

# Delete Node Group IAM Role
delete_iam_role "${NODE_ROLE_NAME}"

# Delete EKS Cluster IAM Role
delete_iam_role "${EKS_ROLE_NAME}"

echo "Teardown complete!"
