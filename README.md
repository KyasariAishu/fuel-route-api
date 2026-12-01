# Fuel Route API

![CI](https://github.com/KyasariAishu/fuel-route-api/actions/workflows/ci.yml/badge.svg)

A Django API that takes a start and a finish location in the USA and returns the driving route, the cheapest fuel stops along it and the total fuel cost. It is packaged as a Docker image, tested and built by GitHub Actions, and deployed to Kubernetes with Argo CD. Everything runs on free tools.

## How the API works

- Geocodes the start and finish with Nominatim (results cached in `geocode_cache.json`), then makes one OSRM routing call.
- Thins the route to about one point per mile and finds fuel stations within 5 miles of it with a KD-tree.
- Picks stops greedily: drive to the next cheaper station in range and buy only what is needed. If none is cheaper, fill up and go to the cheapest station in range. It assumes a 500-mile range and 10 mpg.

Endpoint: `GET` or `POST /api/route/` with `start` and `finish`.

```
http://localhost:8000/api/route/?start=Chicago, IL&finish=Dallas, TX
```

Add `&format=html` to get a map page. The JSON response also contains a `map_url` for it.

| Status | Meaning |
| --- | --- |
| 400 | `start` or `finish` is missing |
| 404 | A location was not found |
| 422 | No feasible fuel plan (a gap longer than the range) |
| 502 | The routing service failed |

Assumptions: the tank starts full, so trips under 500 miles cost $0. Station coordinates are city centres, so route positions are approximate. Duplicate OPIS IDs are reduced to the cheapest price. 26 Canadian locations are skipped because the app covers the USA only, and the geocoder reports them as not found.

## Repository layout

| Path | Purpose |
| --- | --- |
| `routing/` | Django app: views, planner, geo maths, models and tests |
| `fuelroute/` | Django project settings and URLs |
| `data/` | Fuel price CSV |
| `Dockerfile` | Image recipe (Python 3.13 slim, gunicorn) |
| `entrypoint.sh` | Runs migrations, seeds the database on first start, then starts the app |
| `.dockerignore` | Keeps `venv`, `.git`, `.env` and the local database out of the image |
| `.github/workflows/ci.yml` | CI pipeline: test, build image, push to GHCR, update the tag in Git |
| `k8s/` | Kubernetes manifests: namespace, PVC, Deployment, Service and sealed secrets |
| `argocd/application.yaml` | The Argo CD Application that watches `k8s/` |
| `kind-config.yaml` | Local cluster config that maps port 8080 to the Service |
| `check_real.py` | Manual check that calls the live Nominatim and OSRM services (not part of CI) |

## Run locally (Python)

On Windows use WSL2 with Ubuntu.

```bash
git clone https://github.com/KyasariAishu/fuel-route-api.git
cd fuel-route-api
python3 -m venv venv
source venv/bin/activate
pip install -r requirements.txt
cp .env.example .env        # put your own email in NOMINATIM_EMAIL
python manage.py migrate
python manage.py load_fuel_prices data/fuel-prices-for-be-assessment.csv
python manage.py geocode_stations
python manage.py runserver
```

Nominatim requires a real contact email in `.env`. The file is never committed.

## Run with Docker

```bash
docker build -t fuel-route-api:dev .
docker volume create fuel-data
docker run -d --name fuel-api -p 8000:8000 --env-file .env -v fuel-data:/data fuel-route-api:dev
docker logs -f fuel-api
```

- The database path comes from `DB_PATH` (default `/data/db.sqlite3` in the image), so a volume mounted at `/data` keeps the data when the container is deleted.
- On every start `entrypoint.sh` runs `migrate`. It seeds the stations only when the marker file `.seeded` is missing. The marker is written after seeding succeeds, so an interrupted seed is retried on the next start.
- To reset the data: `docker rm -f fuel-api && docker volume rm fuel-data`.
- gunicorn runs 2 workers with 4 threads each and writes its logs to stdout, so `docker logs` shows every request.

## Tests

```bash
python manage.py test routing -v 2
```

The tests are offline and fast: the planner and geo maths are tested directly, and the API tests mock the network calls. `check_real.py` is a manual check that needs internet.

## CI/CD pipeline

```
git push to main
  -> GitHub Actions: test job (Django check + unit tests)
  -> build-and-push job: docker build, push ghcr.io/kyasariaishu/fuel-route-api:<sha> and :latest
  -> bot commit: the new <sha> is written into k8s/deployment.yaml
  -> Argo CD shows OutOfSync
  -> you review the diff and click Sync
  -> Kubernetes replaces the pod, and the app answers on http://localhost:8080
```

- Pull requests run the tests only. Images are built only for a push to `main`, and only after the tests pass.
- Pushes that only touch `k8s/` or `kind-config.yaml` do not start CI (`paths-ignore`), which stops the bot's commit from looping.
- Deployments use the commit SHA tag, never `latest`, so every deployment is traceable and can be rolled back with `git revert`.
- The image package on GHCR is private. CI logs in with the temporary `GITHUB_TOKEN`, and the cluster pulls with a read-only token stored as a sealed secret.

## Kubernetes (kind) and Argo CD

Prerequisites: Docker, `kind` and `kubectl`. Build the whole stack from scratch in this order:

```bash
# 1. cluster, with the 8080 -> 30080 port mapping
kind create cluster --name fuel --config kind-config.yaml

# 2. only when rebuilding: restore the sealing key BEFORE the controller
kubectl apply -f ~/sealed-secrets-key-backup.yaml

# 3. Sealed Secrets controller
kubectl apply -f https://github.com/bitnami/sealed-secrets/releases/download/v0.39.0/controller.yaml

# 4. Argo CD
kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

# 5. tell Argo CD to watch k8s/
kubectl apply -f argocd/application.yaml
```

Then open the Argo CD UI and click Sync:

```bash
kubectl -n argocd port-forward svc/argocd-server 8081:443
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo
```

Go to https://localhost:8081 (accept the self-signed certificate) and log in as `admin`. A rebuilt cluster generates a new password. The first start seeds the database again, which takes a while. When the app shows Synced and Healthy, open `http://localhost:8080/api/route/?start=Chicago, IL&finish=Dallas, TX`.

What is in `k8s/`:

| Object | Notes |
| --- | --- |
| Namespace `fuel` | Groups the app's objects |
| PVC `fuel-data` (1 GiB) | Holds the SQLite database and the `.seeded` marker |
| Deployment `fuel-api` | 1 replica with strategy Recreate, because SQLite is a single file. Startup, readiness and liveness probes check TCP port 8000. The image is pulled with the `ghcr-pull` secret, and `app-env` supplies the environment |
| Service `fuel-api` | NodePort 30080, reached on your laptop through the kind port mapping at localhost:8080 |
| SealedSecrets `app-env` and `ghcr-pull` | Encrypted values that are safe to commit |

Sync is manual on purpose: Argo CD shows OutOfSync after CI commits a new tag, and a person approves the release by clicking Sync.

## Secrets

Nothing secret is committed. Secrets are sealed with Sealed Secrets, so only the controller in the cluster can decrypt them:

```bash
kubectl -n fuel create secret generic app-env --from-env-file=.env \
  --dry-run=client -o yaml | kubeseal --format yaml > k8s/app-env-sealed.yaml
```

The registry login (`ghcr-pull`) is sealed the same way from a token that has only the `read:packages` scope. Read the token with `read -s` so it never appears in shell history, and rotate any token that was shown or pasted somewhere.

Back up the controller's private key outside the repository. Without it a new cluster cannot decrypt the sealed files:

```bash
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > ~/sealed-secrets-key-backup.yaml
```

## Daily workflow

1. `git pull origin main` to get the bot's latest commit.
2. Change code, run `python manage.py test routing`, commit and push to `main`.
3. Watch the Actions tab: test, then build-and-push, then a bot commit on `k8s/deployment.yaml`.
4. In Argo CD: Refresh, read App Diff, Sync.
5. Check `kubectl -n fuel get pods` and open the app.

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `permission denied` on `docker.sock` in WSL | The user is not in the docker group | `sudo usermod -aG docker $USER`, then `wsl --shutdown` |
| `ImagePullBackOff` with 401 | The private image is pulled without credentials | Check that the `ghcr-pull` secret exists in the `fuel` namespace |
| A SealedSecret is missing in the cluster | It was never synced, or the file is empty or invalid | Recreate it with kubeseal, push, then Sync |
| `kubectl` says connection refused on localhost:8080 | No cluster in the kubeconfig | Run `kind create cluster` again |
| `git push` rejected, branches diverged | The CI bot pushed a commit while you worked | `git pull --rebase origin main`, then push |
| Argo CD says invalid username or password | A rebuilt cluster has a new generated password | Read `argocd-initial-admin-secret` again |
| Argo CD shows Degraded or Missing | A pod cannot start, or nothing is synced yet | `kubectl -n fuel describe pod -l app=fuel-api`, then Sync |
| The first request after a restart is slow | The app loads the station data into memory | Expected |

## Known limits and next steps

- SQLite means a single replica, and a pod replacement causes a short gap. More replicas would need a database server.
- In kind, the PVC storage lives inside the node container, so deleting the cluster deletes the data. The app reseeds itself.
- The app is reachable on localhost only. Before exposing it publicly, turn `DEBUG` off, set `ALLOWED_HOSTS` and a real secret key, and add caching or rate limits to respect the Nominatim and OSRM usage policies.
- Possible improvements: a `/healthz` endpoint for HTTP probes, an Ingress with HTTPS, and automatic sync in Argo CD.