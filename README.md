# Payments platform on Amazon EKS: safe releases with GitOps (Argo CD)

Customer path: **customer -> web -> payments-api -> Redis**, all in namespace `nilesh-p`.
Release path: **git push -> GitHub Actions (tests, build, push images to Amazon ECR, write the new version to Git) -> Argo CD syncs the cluster from Git**.

Cluster `eks-checkride-shared` (ap-south-1), namespace `nilesh-p`, ECR `783764579167.dkr.ecr.ap-south-1.amazonaws.com/checkride/nilesh-p`. Customers reach it on the shared ALB at `/nilesh-p/`.

GitHub never logs in to the cluster. Argo CD runs inside the cluster and pulls from this repository.

```
app/payments-api/   Flask API: takes payments, stores them in Redis, reports its version
                    defect.txt = demo switch: none | payments-fail | slow | crash
app/web/            Flask page: calls payments-api through the Service name http://payments-api:8080
k8s/                EVERYTHING Argo CD applies (Kustomize):
                      config, redis, customer-traffic (1 payment/second), PodDisruptionBudgets,
                      web, payments-api-blue, payments-api-green, the live + preview Services,
                      ingress.yaml (shared ALB, path /nilesh-p),
                      smoke-test.yaml (PostSync gate Argo CD runs after every sync)
k8s/release-state.json     which colour is live and which version each colour runs
argocd/application.yaml    the Argo CD Application settings (create it in the Argo CD UI)
scripts/gitops.py   changes versions/colours in k8s/ (used by the workflows)
scripts/*.ps1       status.ps1, check-access.ps1, cleanup.ps1 (drills only)
drills/             7 broken objects for troubleshooting practice
.github/workflows/  release.yml (CI + deploy to idle colour), promote.yml, rollback.yml
docker-compose.yml  runs web + payments-api + Redis on your laptop
VERSION             release number; the pipeline adds the commit, e.g. 1.0.0-a1b2c3d
```

## How a release works

| Step | Who | What happens | Customers |
| --- | --- | --- | --- |
| 1. Push code | You | `git push` to `main` | Unaffected |
| 2. Build | GitHub Actions | 23 tests, 2 images, logs in to AWS with OIDC, pushes to ECR as `api-<VERSION>-<commit>` and `web-<VERSION>-<commit>` | Unaffected |
| 3. Deploy to idle | GitHub Actions | Writes the new version onto the IDLE colour in `k8s/` (one commit). The very first release goes to both colours | Unaffected |
| 4. Sync + gate | Argo CD | Updates the idle colour, then runs `release-smoke-test` (5 test payments on the preview Service, 3 through web) | Unaffected |
| 5. Promote | You click **Actions -> promote** | Switches the live Service selector to the new colour (one commit), Argo CD applies it | Now on the new version |
| 6. Rollback (if needed) | You click **Actions -> rollback** | Switches the selector back (one commit) | Back on the old version in seconds |

## Run it on your laptop first

```
docker compose up --build
```
Open http://localhost:8090 and make a payment. Stop with `Ctrl+C`, then `docker compose down`.

## Connect to the cluster and Argo CD

```powershell
aws eks update-kubeconfig --name eks-checkride-shared --region ap-south-1 --role-arn arn:aws:iam::783764579167:role/eks-checkride-shared-nilesh-p --kubeconfig C:\eks\kubeconfig-checkride.yaml
$env:KUBECONFIG = "C:\eks\kubeconfig-checkride.yaml"
kubectl get pods -n nilesh-p
kubectl -n argocd port-forward svc/argocd-server 8443:443     # then open https://localhost:8443 (user nilesh-p)
```

In Argo CD: **+ NEW APP** -> name `nilesh-payments`, project `nilesh-p`, sync policy Automatic (prune + self-heal),
repository `https://github.com/nileshpandeynpnp-rgb/payments-eks.git`, revision `main`, path `k8s`,
cluster `https://kubernetes.default.svc`, namespace `nilesh-p`. It should become **Synced** and **Healthy**.

Open the app: `kubectl get ingress payments-web -n nilesh-p` shows the ALB address; open `http://<address>/nilesh-p/`.
Or: `kubectl port-forward svc/web 8090:80 -n nilesh-p`, then http://localhost:8090

## Demo commands

| What | How |
| --- | --- |
| Watch customers live | `kubectl logs -f deploy/customer-traffic -n nilesh-p` |
| Good release | change `VERSION` to `1.1.0`, commit, push. Argo CD syncs, gate passes, then **Actions -> promote** |
| Bad release, stopped before customers | set `app/payments-api/defect.txt` to `payments-fail`, commit, push. The gate FAILS in Argo CD; do not promote |
| Fix forward | set `defect.txt` back to `none`, commit, push, promote |
| Instant rollback | **Actions -> rollback -> Run workflow** |
| Faster sync | Argo CD UI -> **Refresh** / **Sync** (otherwise Argo CD checks Git about every 3 minutes) |
| Gate result | `kubectl logs job/release-smoke-test -n nilesh-p` |
| What is live | `.\scripts\status.ps1` or `python scripts/gitops.py show` |
