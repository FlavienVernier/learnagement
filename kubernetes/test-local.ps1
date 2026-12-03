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

# --- 2c. metrics-server (CPU measurements for the autoscalers, kubectl top) ---
Step "2c. Install metrics-server (needed by the HorizontalPodAutoscalers) if missing"
$MetricsServerVersion = "v0.8.0"
$ErrorActionPreference = "Continue"
kubectl get deployment metrics-server -n kube-system *> $null
$metricsMissing = ($LASTEXITCODE -ne 0)
$ErrorActionPreference = "Stop"
if ($metricsMissing) {
    Write-Host "Installing metrics-server $MetricsServerVersion (downloaded from GitHub)..."
    Exec kubectl apply -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/$MetricsServerVersion/components.yaml"
    # LOCAL CLUSTERS ONLY (this script refuses any other context, see step 0): the kubelet of Docker Desktop / kind /
    # minikube uses a self-signed certificate without IP address, which metrics-server rejects
    # ("x509: cannot validate certificate ... doesn't contain any IP SANs"). --kubelet-insecure-tls skips that check.
    # NEVER do this on a shared/production cluster: use the provider's metrics-server, or kubelet serving
    # certificates signed by the cluster CA (kubeadm: serverTLSBootstrap: true).
    $patch = '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
    Exec kubectl -n kube-system patch deployment metrics-server --type=json -p $patch.Replace('"', '\"')
} else {
    Write-Host "metrics-server already installed."
}
Exec kubectl wait --timeout=5m -n kube-system deployment/metrics-server --for=condition=Available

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

# These 3 values MUST be identical in the auth Secret (Backend, Next.js, Dash) and in the PHP .env below
# (Docker Compose generates them in env.py and shares them through the same .env file).
$jwtKey = "local-test-signing-key-change-me-0123456789"
# PHP -> Backend /token-cas: proves the CAS login request comes from PHP (the Backend refuses CAS logins without it).
$casServiceToken = "local-test-cas-service-token-0123456789abcdef"
# PHP -> Backend /token: lets the Backend trust the X-Client-IP header sent by PHP (per-client login throttling).
$internalProxySecret = "local-test-internal-proxy-secret-0123456789"
kubectl -n $Namespace create secret generic learnagement-auth-secrets `
    --from-literal=JWT_SIGNING_KEY=$jwtKey `
    --from-literal=CAS_SERVICE_TOKEN=$casServiceToken `
    --from-literal=INTERNAL_PROXY_SECRET=$internalProxySecret `
    --dry-run=client -o yaml | kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "auth secret failed" }

# CAS_ALLOWED_GROUPS_4_*: university groups (CN, space-separated) giving the role of a user at his FIRST CAS login.
# Same placeholder values as Docker Compose (__env_skeleton.env): the real groups are not known yet and must be
# provided by the person in charge of the production deployment. Until then, a first CAS login is refused (403),
# exactly as with Docker Compose.
kubectl -n $Namespace create configmap learnagement-app-config `
    --from-literal=SESSION_TIMEOUT=3600 `
    --from-literal=INSTANCE_URL=localhost `
    --from-literal=FRONT_PHP_PORT=40080 `
    --from-literal=FRONT_NEXTAUTH_PORT=43000 `
    --from-literal=CAS_ALLOWED_GROUPS_4_ADMINISTRATIF=CAS_ALLOWED_GROUPS_4_ADMINISTRATIF `
    --from-literal=CAS_ALLOWED_GROUPS_4_ENSEIGNANT=CAS_ALLOWED_GROUPS_4_ENSEIGNANT `
    --from-literal=CAS_ALLOWED_GROUPS_4_ETUDIANT=CAS_ALLOWED_GROUPS_4_ETUDIANT `
    --dry-run=client -o yaml | kubectl apply -f -
if ($LASTEXITCODE -ne 0) { throw "app config failed" }

# PHP .env, built from the variables front_PHP actually reads (getenv / $_ENV), checked in the source.
# No database credentials here on purpose: PHP only talks to the Backend.
# TRUSTED_PROXY_IPS: PHP reads the real client IP from X-Forwarded-For only when the request comes from a trusted
# proxy (front_PHP/utils/apiProxy.php getClientIp). Here the proxy is the Envoy Gateway Pod, whose IP changes at each
# restart but always belongs to the Pod network: trust the node's Pod CIDR (Compose trusts the Traefik IP instead).
# kind/minikube declare it in node.spec.podCIDR; Docker Desktop does not: use the /16 of a running Pod's IP instead
# (the Envoy Gateway controller, installed at step 2b).
$podCidr = "$(kubectl get node -o jsonpath='{.items[0].spec.podCIDR}')".Trim()
if (-not $podCidr) {
    $podIp = "$(kubectl -n envoy-gateway-system get pod -l control-plane=envoy-gateway -o jsonpath='{.items[0].status.podIP}')".Trim()
    if ($podIp -notmatch '^(\d+)\.(\d+)\.\d+\.\d+$') { throw "Could not determine the Pod network of the local cluster" }
    $podCidr = "$($Matches[1]).$($Matches[2]).0.0/16"
}
Write-Host "Trusted proxy network for PHP (Pod network): $podCidr"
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
CAS_SERVICE_TOKEN=$casServiceToken
INTERNAL_PROXY_SECRET=$internalProxySecret
TRUSTED_PROXY_IPS=$podCidr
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
# Pods read Secrets/ConfigMaps only when they start, and step 3 may have changed them: restart the services so they
# use the current values. RollingUpdate: one new copy is ready before an old one stops, so no outage.
Exec kubectl -n $Namespace rollout restart deployment/backend deployment/front-php deployment/front-nextjs deployment/front-dash

Step "5. Wait for the Pods (MySQL first, then everything else)"
# "rollout status" does not work with the OnDelete update strategy used by MySQL: wait for a Ready replica instead.
kubectl -n $Namespace wait --for=jsonpath='{.status.readyReplicas}'=1 statefulset/mysql --timeout=600s
kubectl -n $Namespace wait --for=condition=Complete job/backend-init --timeout=600s
# "rollout status" (not "wait Available"): an old copy keeps the Deployment Available while the restarted one starts.
foreach ($deployment in "redis", "backend", "front-php", "front-nextjs", "front-dash") {
    kubectl -n $Namespace rollout status "deployment/$deployment" --timeout=600s
}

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
  - Autoscaling: each stateless service starts with 1 copy and grows with CPU load.
      kubectl -n $Namespace get hpa            (targets: "cpu: <unknown>" for ~1 min after start is normal)
      kubectl -n $Namespace top pods
      Load test:  python kubernetes/load-test.py --help
  - The Backend stays internal. To test it directly:  kubectl -n $Namespace port-forward svc/backend 4000:4000
  - Then:  python tests/integration/smoke_services.py --backend http://localhost:4000 --php http://localhost:40080 --next http://localhost:43000 --dash http://localhost:48050
  - Clean up everything:  kubectl delete namespace $Namespace
    (Envoy Gateway stays installed; remove it with:  kubectl delete namespace envoy-gateway-system)
    (metrics-server stays installed; remove it with:
       kubectl delete -f https://github.com/kubernetes-sigs/metrics-server/releases/download/$MetricsServerVersion/components.yaml)
"@
