# Payments platform on Amazon EKS: safe releases (checkride kit)

Customer path: **customer -> web -> payments-api -> Redis**, all in namespace `nilesh-p`.
Release path: **git push -> GitHub Actions (tests, build, push images) -> runner on my laptop -> blue-green release on EKS**.

```
app/payments-api/   Flask API: takes payments, stores them in Redis, reports its version
                    defect.txt = demo switch: none | payments-fail | slow | crash
app/web/            Flask page: calls payments-api through the Service name http://payments-api:8080
k8s/base/           ConfigMap, Redis, customer-traffic (1 payment per second), PodDisruptionBudgets
k8s/templates/      web Deployment+Service, payments-api Deployment (blue/green), payments-api Services
k8s/optional/       web-public.yaml: LoadBalancer Service, only if the Infra team allows it
scripts/            release.ps1, rollback.ps1, status.ps1, check-access.ps1, cleanup.ps1, promote-to-ecr.ps1
drills/             7 broken objects for troubleshooting practice
.github/workflows/  release.yml (CI/CD), rollback.yml (one-click rollback)
VERSION             release number; the pipeline adds the commit, e.g. 1.0.0-a1b2c3d
docker-compose.yml  runs web + payments-api + Redis on your laptop
```

## Run it on your laptop first

```
docker compose up --build
```
Open http://localhost:8080 and make a payment. Stop with `Ctrl+C`, then `docker compose down`.

## One-time setup (Windows, PowerShell)

1. **Check kubectl works** in a normal PowerShell window: `kubectl get pods -n nilesh-p`.
2. **Allow scripts** (once): `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`
3. **Unzip the kit**, then in the kit folder: `Get-ChildItem -Recurse | Unblock-File`
4. **Check access**: `.\scripts\check-access.ps1` must end with `ALL GOOD`.
5. **Create a GitHub repository** (e.g. `payments-eks`, empty, no README), then in the kit folder:
   ```
   git init -b main
   git add .
   git commit -m "Payments platform: first release"
   git remote add origin https://github.com/<you>/payments-eks.git
   git push -u origin main
   ```
   The **release** workflow starts. The `build` job runs on GitHub's machine; `deploy` waits for your runner.
6. **Make both images public** (GitHub keeps new images private): GitHub -> your profile -> **Packages** ->
   `payments-api` -> **Package settings** -> **Change visibility** -> **Public**. Same for `payments-web`.
7. **Install the runner on your laptop**: repo **Settings -> Actions -> Runners -> New self-hosted runner -> Windows x64**.
   Run the commands it shows. When `config.cmd` asks for labels, type `eks-laptop`.
   Start it with `.\run.cmd` **from a PowerShell window where kubectl works**. Leave that window open.
8. **Set repository variables**: **Settings -> Secrets and variables -> Actions -> Variables**:
   - `KUBECONFIG_PATH` = full path of your kubeconfig, e.g. `C:\Users\nilesh\eks\kubeconfig-nilesh-p.yaml`
   - `K8S_NAMESPACE` = `nilesh-p`
9. **Re-run** the release workflow (Actions -> release -> Re-run jobs) if `deploy` already failed. When it is green:
   `.\scripts\status.ps1`

Open the page: `kubectl port-forward svc/web 8080:80 -n nilesh-p`, then http://localhost:8080

## Demo commands

| What | How |
| --- | --- |
| Watch customers live | `kubectl logs -f deploy/customer-traffic -n nilesh-p` |
| Good release | change `VERSION` to `1.1.0`, commit, push |
| Bad release, stopped before customers | set `app/payments-api/defect.txt` to `payments-fail`, commit, push. Pipeline goes red at Gate 3; customers never see it |
| Fix forward | set `defect.txt` back to `none`, commit, push |
| Instant rollback | GitHub: Actions -> rollback -> Run workflow (or `.\scripts\rollback.ps1`) |
| What is live | `.\scripts\status.ps1` |

## Optional: Amazon ECR instead of GitHub's registry

If the Infra team gives your role ECR push access: set variables `REGISTRY` = `ecr` and
`ECR_REPOSITORY` = `<account>.dkr.ecr.ap-south-1.amazonaws.com/<repo>`. The deploy job then copies
each tested image into ECR (needs Docker Desktop running) and the cluster pulls from ECR.

## Private images instead of public (optional)

`kubectl create secret docker-registry ghcr-pull --docker-server=ghcr.io --docker-username=<github user> --docker-password=<token with read:packages> -n nilesh-p`
The Deployments already reference `ghcr-pull`.

## Clean up

`.\scripts\cleanup.ps1`
