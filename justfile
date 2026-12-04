# Default: list all available recipes
default:
    @just --list

# Install ArgoCD CLI
install-argocd:
    @echo "Installing ArgoCD CLI..."
    curl -sSL -o argocd-linux-amd64 https://github.com/argoproj/argo-cd/releases/latest/download/argocd-linux-amd64
    sudo install -m 555 argocd-linux-amd64 /usr/local/bin/argocd
    rm argocd-linux-amd64
    @echo "ArgoCD CLI installed successfully"
    argocd version

# Render a specific template from root-app chart
test-render template_name:
    @echo "Rendering {{template_name}} template..."
    @mkdir -p .test
    helm template root-app charts/root-app --values charts/root-app/values.yaml --show-only templates/{{template_name}}.yaml > .test/{{template_name}}-rendered.yaml
    @echo "Rendered {{template_name}} template to .test/{{template_name}}-rendered.yaml"

# Expand ArgoCD Application to full Kubernetes manifests
expand-app app_name:
    ./scripts/expand-app.sh {{app_name}}

# Initialize Polaris catalog, roles, and grants
init-polaris:
    ./scripts/init-polaris-catalog.sh

# Get a Zitadel access token for Polaris/Trino flows
get-zitadel-token *args:
    ./scripts/get-zitadel-token.sh {{args}}

# Register existing Iceberg table metadata in Polaris
migrate-iceberg-to-polaris *args:
    ./scripts/migrate-iceberg-to-polaris.sh {{args}}

push message:
    @echo "Push changes to the repository"
    git add .
    git commit -m "{{message}}"
    git push

# Generate SQL commands to create a user, database, and grant schema privileges
# Usage: just generate-db-sql username dbname
# Example: just generate-db-sql myuser mydb
generate-db-sql username dbname:
    # Generate random password
    @export PASSWORD=$(openssl rand -base64 32 | tr -dc 'a-zA-Z0-9' | head -c 32) && \
    echo "=== Generated Password: $PASSWORD ===" && \
    echo "" && \
    echo "-- Create user with password:" && \
    echo "CREATE USER \"{{username}}\" WITH PASSWORD '$PASSWORD';" && \
    echo "" && \
    echo "-- Create database with user as owner (grants all privileges automatically):" && \
    echo "CREATE DATABASE \"{{dbname}}\" OWNER \"{{username}}\";" && \
    echo "" && \
    echo "-- Ensure future objects created by others are accessible:" && \
    echo "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO \"{{username}}\";" && \
    echo "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO \"{{username}}\";"

# ============================================================================
# ArgoCD Management Recipes
# ============================================================================

# Usage: just backup-argocd [namespace]   (ArgoCD is installed in "default")
# Backup ArgoCD config and state, INCLUDING ArgoCD Secret data (base64 = plaintext)
backup-argocd ns="default":
    #!/usr/bin/env bash
    set -euo pipefail
    umask 077 # backup holds Secret data: owner-only dirs/files
    BACKUP_DIR=".backups/argocd/$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$BACKUP_DIR"
    echo "=== Backing up ArgoCD (namespace {{ns}}) to $BACKUP_DIR ==="
    dump() { # dump <file> <kubectl get args...>; scoped to ArgoCD objects only, never the whole namespace
        local file="$1"; shift
        kubectl get "$@" -n {{ns}} -o yaml > "$BACKUP_DIR/$file"
        echo "$file:"; kubectl get "$@" -n {{ns}} -o name | sed 's/^/  /'
    }
    dump applications.yaml applications.argoproj.io
    dump appprojects.yaml appprojects.argoproj.io
    dump configmaps.yaml configmaps -l app.kubernetes.io/part-of=argocd
    dump workloads.yaml deployments,statefulsets -l app.kubernetes.io/part-of=argocd
    dump secrets-chart.yaml secrets -l app.kubernetes.io/part-of=argocd
    dump secrets-repo.yaml secrets -l argocd.argoproj.io/secret-type
    dump secrets-core.yaml secrets argocd-secret argocd-redis --ignore-not-found
    cp charts/argo-cd/Chart.yaml charts/argo-cd/values.yaml "$BACKUP_DIR/"
    echo ""
    echo "Backup completed: $BACKUP_DIR"
    echo "WARNING: contains ArgoCD Secret data. Delete it when no longer needed; 'just sync-backups-to-s3' would upload it."

# Backup all Kubernetes applications across all namespaces
backup-all-apps:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "=== Backing up all Kubernetes applications ==="
    BACKUP_DIR=".backups/all-apps/$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$BACKUP_DIR"
    echo "Backup directory: $BACKUP_DIR"
    echo ""
    echo "Backing up all deployments..."
    kubectl get deployments --all-namespaces -o yaml > "$BACKUP_DIR/deployments.yaml"
    echo "Backing up all statefulsets..."
    kubectl get statefulsets --all-namespaces -o yaml > "$BACKUP_DIR/statefulsets.yaml"
    echo "Backing up all services..."
    kubectl get services --all-namespaces -o yaml > "$BACKUP_DIR/services.yaml"
    echo "Backing up all configmaps..."
    kubectl get configmaps --all-namespaces -o yaml > "$BACKUP_DIR/configmaps.yaml"
    echo "Backing up all ingresses..."
    kubectl get ingresses --all-namespaces -o yaml > "$BACKUP_DIR/ingresses.yaml"
    echo "Backing up all PVCs..."
    kubectl get pvc --all-namespaces -o yaml > "$BACKUP_DIR/pvcs.yaml"
    echo "Backing up all ArgoCD applications..."
    kubectl get applications --all-namespaces -o yaml > "$BACKUP_DIR/argocd-applications.yaml" 2>/dev/null || echo "No ArgoCD applications found"
    echo ""
    echo "✅ Backup completed: $BACKUP_DIR"

# Sync .backups directory to S3 using AWS profile
# Usage: just sync-backups-to-s3 <aws-profile> <s3-bucket> [prefix]
# Example: just sync-backups-to-s3 my-profile s3://my-bucket
# Example with prefix: just sync-backups-to-s3 my-profile s3://my-bucket helm-backups
sync-backups-to-s3 profile bucket prefix="":
    #!/usr/bin/env bash
    set -euo pipefail
    echo "=== Syncing backups to S3 ==="
    echo "AWS Profile: {{profile}}"
    echo "S3 Bucket: {{bucket}}"
    if [ -n "{{prefix}}" ]; then
        S3_PATH="{{bucket}}/{{prefix}}"
        echo "Prefix: {{prefix}}"
    else
        S3_PATH="{{bucket}}"
    fi
    echo "Full S3 Path: $S3_PATH"
    echo ""
    if [ ! -d ".backups" ]; then
        echo "❌ Error: .backups directory does not exist"
        exit 1
    fi
    echo "Starting sync..."
    AWS_PROFILE={{profile}} aws s3 sync .backups "$S3_PATH" --exclude "*.git/*"
    echo ""
    echo "✅ Backup sync completed to $S3_PATH"

# Upgrade ArgoCD to a specific chart version
# Usage: just upgrade-argocd <version>
# Example: just upgrade-argocd 8.0.0
upgrade-argocd version:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "=== ArgoCD Upgrade Process ==="
    # Indented version: is the argo-cd dependency; the top-level one is the wrapper chart's own version
    CURRENT_VERSION=$(grep -E '^\s+version:' charts/argo-cd/Chart.yaml | awk '{print $2}')
    echo "Current chart version: $CURRENT_VERSION"
    echo "Target chart version: {{version}}"
    echo ""
    echo "⚠️  This will update charts/argo-cd/Chart.yaml"
    echo ""
    read -p "Continue with upgrade? (y/N): " confirm
    if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
        echo "Upgrade cancelled"
        exit 1
    fi
    echo ""
    echo "Updating Chart.yaml..."
    sed -i -E 's/^(\s+version:).*/\1 {{version}}/' charts/argo-cd/Chart.yaml
    echo "Running helm dependency update..."
    helm dependency update charts/argo-cd
    echo ""
    echo "Testing template rendering..."
    helm template argo-cd charts/argo-cd --values charts/argo-cd/values.yaml > /dev/null
    echo ""
    echo "Running helm lint..."
    helm lint charts/argo-cd
    echo ""
    echo "✅ Upgrade preparation complete!"
    echo ""
    echo "Next steps:"
    echo "1. Review the changes: git diff charts/argo-cd/"
    echo "2. Test the rendered templates: helm template argo-cd charts/argo-cd"
    echo "3. Commit when ready: git add charts/argo-cd && git commit -m 'Upgrade ArgoCD to {{version}}'"
    echo "4. Validate after deployment: just validate-argocd"

# Rollback ArgoCD to a specific chart version
# Usage: just rollback-argocd <version>
# Example: just rollback-argocd 7.3.6
rollback-argocd version:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "=== ArgoCD Rollback Process ==="
    # Indented version: is the argo-cd dependency; the top-level one is the wrapper chart's own version
    CURRENT_VERSION=$(grep -E '^\s+version:' charts/argo-cd/Chart.yaml | awk '{print $2}')
    echo "Current chart version: $CURRENT_VERSION"
    echo "Rollback to version: {{version}}"
    echo ""
    echo "⚠️  This will revert charts/argo-cd/Chart.yaml"
    echo ""
    read -p "Continue with rollback? (y/N): " confirm
    if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
        echo "Rollback cancelled"
        exit 1
    fi
    echo ""
    echo "Updating Chart.yaml..."
    sed -i -E 's/^(\s+version:).*/\1 {{version}}/' charts/argo-cd/Chart.yaml
    echo "Running helm dependency update..."
    helm dependency update charts/argo-cd
    echo ""
    echo "Testing template rendering..."
    helm template argo-cd charts/argo-cd --values charts/argo-cd/values.yaml > /dev/null
    echo ""
    echo "✅ Rollback preparation complete!"
    echo ""
    echo "Next steps:"
    echo "1. Review the changes: git diff charts/argo-cd/"
    echo "2. Commit when ready: git add charts/argo-cd && git commit -m 'Rollback ArgoCD to {{version}}'"
    echo "3. Validate after deployment: just validate-argocd"

# Validate ArgoCD deployment
# Usage: just validate-argocd [namespace]   (ArgoCD is installed in "default")
validate-argocd ns="default":
    @echo "=== Validating ArgoCD Deployment ==="
    @echo ""
    @echo "📊 ArgoCD Pods Status:"
    @kubectl get pods -n {{ns}} -l app.kubernetes.io/part-of=argocd 2>/dev/null || echo "❌ ArgoCD namespace not found or no pods running"
    @echo ""
    @echo "📦 ArgoCD Applications:"
    @kubectl get applications.argoproj.io -n {{ns}} 2>/dev/null || echo "❌ No ArgoCD applications found"
    @echo ""
    @echo "🔍 ArgoCD Server Version:"
    @kubectl get deployment argo-cd-argocd-server -n {{ns}} -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo "❌ ArgoCD server deployment not found"
    @echo ""
    @echo ""
    @echo "🔍 Chart Version:"
    @grep -E '^\s+version:' charts/argo-cd/Chart.yaml
    @echo ""
    @echo "✅ Validation complete"

# Show available ArgoCD chart versions
list-argocd-versions:
    @echo "=== Available ArgoCD Chart Versions ==="
    @echo ""
    @helm repo update argo > /dev/null
    @helm search repo argo/argo-cd --versions | head -30
