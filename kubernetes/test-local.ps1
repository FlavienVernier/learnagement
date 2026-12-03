# Purpose: build the 4 images, create throwaway test secrets and deploy the Learnagement Kubernetes base on a LOCAL cluster.
# Usage (PowerShell, from the repository root):  .\kubernetes\test-local.ps1
# Options: -SkipBuild  reuse images already built.
# WARNING: local test only. Values below are throwaway; never use them anywhere real.
# Options: -DataDir    folder of test data SQL scripts (default: db/freeData/small_set, versioned in git,
#                      so everybody gets the same data; it includes V0.3.9 which fills "login" from "mail").
param(
    [switch]$SkipBuild,
    [string]$DataDir = "db/freeData/small_set"
)

$ErrorActionPreference = "Stop"
$Namespace = "learnagement"

function Step($message) { Write-Host "`n=== $message ===" -ForegroundColor Cyan }

function Exec {
    & $args[0] $args[1..($args.Count - 1)]
    if ($LASTEXITCODE -ne 0) { throw "Command failed: $($args -join ' ')" }
}

# --- 0. Safety checks -------------------------------------------------------
Step "0. Check the cluster you are about to use"
$context = (kubectl config current-context).Trim()
Write-Host "Current kubectl context: $context"
if ($context -notmatch "^(docker-desktop|kind-.*|minikube)$") {
    throw "Context '$context' does not look like a LOCAL cluster. Stop here to avoid touching a shared cluster."
}
Exec kubectl get nodes

# --- 1. Build images (one at a time: Next.js needs a lot of RAM) -------------
$images = @(
    @{ Name = "learnagement/backend-k8s:ci-local";     File = "docker/kubernetes/backend/Dockerfile" },
    @{ Name = "learnagement/front-php-k8s:ci-local";   File = "docker/kubernetes/front-php/Dockerfile" },
    @{ Name = "learnagement/front-dash:ci-local";      File = "docker/kubernetes/front-dash/Dockerfile" },
    @{ Name = "learnagement/front-nextjs:ci-local";    File = "docker/kubernetes/front-nextjs/Dockerfile" }
)

if (-not $SkipBuild) {
    Step "1. Build the 4 images (Next.js last, it is the heaviest)"
    foreach ($image in $images) {
        Write-Host "Building $($image.Name)..."
        Exec docker build -f $image.File -t $image.Name .
    }
}

# --- 2. Make images visible to the cluster -----------------------------------
Step "2. Make the images available to the cluster"
if ($context -like "kind-*") {
    $clusterName = $context -replace "^kind-", ""
    foreach ($image in $images) { Exec kind load docker-image $image.Name --name $clusterName }
} else {
    Write-Host "Context '$context': locally built images are normally visible directly, nothing to load."
}

# --- 2b. Gateway controller (public entry point) ------------------------------
Step "2b. Install Envoy Gateway (Gateway API controller) if missing"
$EnvoyGatewayVersion = "v1.10.0"
# "NotFound" is written to stderr: do not let $ErrorActionPreference=Stop turn it into a fatal error.
$ErrorActionPreference = "Continue"
kubectl get deployment envoy-gateway -n envoy-gateway-system *> $null
$envoyMissing = ($LASTEXITCODE -ne 0)
$ErrorActionPreference = "Stop"
if ($envoyMissing) {
    Write-Host "Installing Envoy Gateway $EnvoyGatewayVersion (downloaded from GitHub)..."
    Exec kubectl apply --server-side -f "https://github.com/envoyproxy/gateway/releases/download/$EnvoyGatewayVersion/install.yaml"
} else {
    Write-Host "Envoy Gateway already installed."
}
Exec kubectl wait --timeout=5m -n envoy-gateway-system deployment/envoy-gateway --for=condition=Available
Exec kubectl apply -f kubernetes/overlays/local/envoy-gatewayclass.yaml

# --- 3. Namespace + throwaway secrets ---------------------------------------
Step "3. Create namespace, secrets and config (test values)"
kubectl create namespace $Namespace --dry-run=client -o yaml | kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "namespace creation failed" }

kubectl -n $Namespace create secret generic learnagement-database-credentials `
    --from-literal=MYSQL_DATABASE=learnagement `
    --from-literal=MYSQL_USER=learn `
    --from-literal=MYSQL_PASSWORD=test-password-1234 `
    --from-literal=MYSQL_ROOT_PASSWORD=test-root-1234 `
    --dry-run=client -o yaml | kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "database secret failed" }

$jwtKey = "local-test-signing-key-change-me-0123456789"   # MUST be identical in the auth Secret and in the PHP .env
kubectl -n $Namespace create secret generic learnagement-auth-secrets `
    --from-literal=JWT_SIGNING_KEY=$jwtKey `
    --dry-run=client -o yaml | kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "auth secret failed" }

kubectl -n $Namespace create configmap learnagement-app-config `
    --from-literal=SESSION_TIMEOUT=3600 `
    --from-literal=INSTANCE_URL=localhost `
    --from-literal=FRONT_PHP_PORT=40080 `
    --from-literal=FRONT_NEXTAUTH_PORT=43000 `
    --dry-run=client -o yaml | kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "app config failed" }

# PHP .env, built from the variables front_PHP actually reads (getenv / $_ENV), checked in the source.
# No database credentials here on purpose: PHP only talks to the Backend.
$phpEnv = Join-Path $env:TEMP "learnagement-php.env"
@"
ENV=dev
INSTANCE_PROTOCOL=http
FRONT_PHP_PROTOCOL=http
INSTANCE_URL=localhost
BACKEND_PYTHON_DOCKER_URL=backend
BACKEND_PYTHON_DOCKER_PORT=4000
BACKEND_PYTHON_PORT=4000
FRONT_PHP_PORT=40080
FRONT_NEXTAUTH_PORT=43000
FRONT_DASH_PORT=48050
JWT_SIGNING_KEY=$jwtKey
CAS_MOCK_ENABLED=true
CAS_HOST=http://cas.invalid
CAS_ALLOWED_GROUPS=local-test-group
CAS_SERVICE_TOKEN=local-test-token
"@ | Set-Content -Path $phpEnv -Encoding ascii

kubectl -n $Namespace create secret generic learnagement-php-runtime `
    --from-file=.env=$phpEnv `
    --dry-run=client -o yaml | kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "php runtime secret failed" }
Remove-Item $phpEnv -Force

# MySQL init scripts: db/sql = schema, $DataDir = test data (default: the versioned db/freeData/small_set,
# NOT the local, git-ignored db/data used by Docker Compose, which may be outdated on each machine).
# MySQL runs them in alphabetical order, only when its data volume is empty.
# Server-side apply: the ConfigMap (~450 KB) is too large for the client-side "last-applied" annotation (256 KB).
$sqlFiles = @(Get-ChildItem db/sql -Filter *.sql -File)
if ($sqlFiles.Count -eq 0) { throw "No SQL init script found in db/sql" }
if (-not (Test-Path $DataDir)) { throw "Test data folder not found: $DataDir" }
$dataFiles = @(Get-ChildItem $DataDir -Filter *.sql -File)
$sqlFiles += $dataFiles
Write-Host "MySQL init scripts: $($sqlFiles.Count) files (schema: db/sql, test data: $DataDir -> $($dataFiles.Count) files)"
$fromFileArgs = $sqlFiles | ForEach-Object { "--from-file=$($_.Name)=$($_.FullName)" }
kubectl -n $Namespace create configmap learnagement-mysql-init @fromFileArgs --dry-run=client -o yaml |
    kubectl apply --server-side --force-conflicts -f -
if ($LASTEXITCODE -ne 0) { throw "mysql init configmap failed" }

# --- 4. Deploy -----------------------------------------------------------------
Step "4. Deploy with the local overlay"
# A finished Job is immutable and never re-run by "apply": delete it so the DB init (backend-init) runs again.
Exec kubectl -n $Namespace delete job backend-init --ignore-not-found
Exec kubectl apply -k kubernetes/overlays/local

Step "5. Wait for the Pods (MySQL first, then everything else)"
# "rollout status" does not work with the OnDelete update strategy used by MySQL: wait for a Ready replica instead.
kubectl -n $Namespace wait --for=jsonpath='{.status.readyReplicas}'=1 statefulset/mysql --timeout=600s
kubectl -n $Namespace wait --for=condition=Complete job/backend-init --timeout=600s
kubectl -n $Namespace wait --for=condition=Available deployment --all --timeout=600s

Step "6. Result"
kubectl -n $Namespace get pods -o wide

Write-Host @"

Next steps (manual):
  - If a Pod is not Running:  kubectl -n $Namespace describe pod <name>   and   kubectl -n $Namespace logs <name>
  - The database is initialised from db/sql + $DataDir on the FIRST start only (empty volume).
    Test accounts log in with their e-mail address as login.
    To reload it from scratch:  kubectl delete namespace $Namespace   then run this script again.
  - Open the app through the Gateway (stop the Docker Compose stack first: same ports):
      PHP     http://localhost:40080
      Next.js http://localhost:43000
      Dash    http://localhost:48050
    Gateway status:  kubectl -n $Namespace get gateway,httproute
  - The Backend stays internal. To test it directly:  kubectl -n $Namespace port-forward svc/backend 4000:4000
  - Then:  python tests/integration/smoke_services.py --backend http://localhost:4000 --php http://localhost:40080 --next http://localhost:43000 --dash http://localhost:48050
  - Clean up everything:  kubectl delete namespace $Namespace
    (Envoy Gateway stays installed; remove it with:  kubectl delete namespace envoy-gateway-system)
"@
