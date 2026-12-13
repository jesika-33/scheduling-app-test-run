# Scheduling app (test application for the autoscaling project)

A small Calendly-style app. You pick who you are, pick someone to meet, see the times when **both of you are
free**, and book one. The meeting then appears on **both** calendars, and a "My calendar" page shows your
past meetings and your future ones.

The app is deliberately simple. It exists to give the Kubernetes autoscaling experiments a **realistic,
database-heavy workload**. The cloud platform around it (Terraform, Kubernetes, CI/CD, Prometheus) is the
actual project; this folder is the "app part".

## Contents

1. [Folder map](#folder-map)
2. [How the app works](#how-the-app-works)
3. [Run it on your own machine](#run-it-on-your-own-machine)
4. [Run the tests](#run-the-tests)
5. [Deploy to Kubernetes](#deploy-to-kubernetes)
6. [How this connects to your experiments](#how-this-connects-to-your-experiments)
7. [Design decisions](#design-decisions-and-why)
8. [Limitations and what was not tested](#limitations-and-what-was-not-tested)

---

## Folder map

```
scheduling-app/
├── docker-compose.yml        Runs database + API + frontend together on your laptop
├── api/                      The backend (Python, FastAPI)
│   ├── Dockerfile            Packages the API into a container image
│   ├── requirements.txt      Python libraries the API needs
│   ├── requirements-dev.txt  Extra libraries for running the tests
│   ├── seed.py               Fills the database with named people, events, history and meetings
│   ├── app/
│   │   ├── main.py           Starts the app; health checks; collects metrics for every request
│   │   ├── routes.py         All the endpoints (users, events, availability, bookings, calendar)
│   │   ├── clock.py          "What time is it?" in one place (tests freeze it)
│   │   ├── availability.py   The "which slots are free?" logic (no database, easy to test)
│   │   ├── models.py         Database tables
│   │   ├── schemas.py        Shape and validation of requests and responses
│   │   ├── db.py             Database connection
│   │   ├── metrics.py        Prometheus metric definitions
│   │   └── config.py         Settings read from environment variables
│   └── tests/                45 automated tests
├── frontend/                 The web pages (plain HTML/JS, served by nginx)
│   ├── public/
│   │   ├── index.html        "Book a time" page
│   │   ├── calendar.html     "My calendar" page (week view, upcoming meetings, history)
│   │   ├── shared.js         Code both pages share (API calls, "I am" picker, date helpers)
│   │   └── style.css
│   ├── nginx.conf            Forwards /api/... calls to the API
│   └── Dockerfile
└── k8s/                      Kubernetes manifests (YAML)
    ├── 00-namespace.yaml     A separate "scheduling" namespace
    ├── 10-postgres.yaml      PostgreSQL inside the cluster
    ├── 20-api.yaml           API Deployment + Service
    ├── 30-frontend.yaml      Frontend Deployment + Service
    ├── 40-ingress.yaml       Routes outside traffic: /api -> API, / -> frontend
    ├── 50-hpa-cpu.yaml       Baseline autoscaler (scale on CPU)
    └── optional/
        ├── keda-scaledobject-rps.yaml  Alternative autoscaler (scale on requests/second)
        └── servicemonitor.yaml         Lets Prometheus discover the API's metrics
```

---

## How the app works

### The request path

```
Browser ──> nginx (frontend) ──/api/──> API (FastAPI) ──> PostgreSQL
                                           │
                                           └── /metrics  <── Prometheus scrapes this
```

In Kubernetes the Ingress sends `/api/...` straight to the API pods and everything else to the frontend.
Load tests should hit `/api/...` directly, so the frontend is not part of the measurement.

### The two web pages

| Page | What you can do |
| --- | --- |
| **Book a time** (`index.html`) | Choose who you are (top right, remembered in your browser) and who you want to meet. See only the slots where **both** of you are free. The "Week of" date cannot go before today, past days are greyed out and marked "Past", and today only shows times from now on. Click a slot to book it. |
| **My calendar** (`calendar.html`) | A week view (Mon-Sun) of everything on your calendar, with previous / next week buttons and a date jump, so you can browse **past weeks and future weeks**. Below it: your **upcoming meetings** and your **meeting history** (newest first, "Show older meetings" for more). Click a meeting in either list to jump to its week. |

Meetings you booked are blue, meetings someone else booked with you are purple, and other busy time is amber.
There is no login: "I am" is just a menu. That is enough for a demo and for load tests.

### The data (3 tables)

| Table | Meaning | Key columns |
| --- | --- | --- |
| `users` | People who own a calendar | name, email (unique) |
| `events` | Time a user is already busy (lunch, focus time) | user_id, start_time, end_time |
| `bookings` | A meeting between **two** users | host_id (who was booked), guest_id (who booked), start_time, end_time |

A slot is **free** for a person only if it overlaps no event and no booking in which that person is **either**
the host or the guest. So one booking blocks both people's calendars. Times are stored in UTC.
`events` and `bookings` are indexed by (person, start time), because every availability query asks for
"one person's items in one week" (bookings are indexed for both the host and the guest side).

### The endpoints

Interactive documentation with a "try it out" button is available at `http://localhost:8000/docs`.

| Method and path | What it does | Result codes |
| --- | --- | --- |
| `GET /api/availability?user_id=1&viewer_id=2&week_start=2026-11-02&slot_minutes=60` | **Which slots are free this week?** Read-only. Mon-Fri, 09:00-17:00 UTC, fixed-length slots. **Slots that already started are never returned.** With `viewer_id` (you), only slots where both people are free are returned. | 200, 404 unknown user |
| `POST /api/bookings` | **Book a meeting.** Body: `host_id` (who you want to meet), `guest_id` (you), `start_time`, `end_time`. Goes on **both** calendars. | 201 booked, 409 one of you is busy then, 404 unknown user, 422 invalid times / time in the past / booking yourself |
| `GET /api/users/{id}/calendar` | **One person's whole calendar**: events plus meetings (as host or as guest). Options: `start`, `end` (only that window), `kind` (`all`, `events`, `bookings`), `order` (`asc`, `desc`), `limit`, `offset`. | 200, 404 |
| `POST /api/users`, `GET /api/users`, `GET /api/users/{id}` | Create and list users | 201 / 200, 409 duplicate email |
| `POST /api/events`, `GET /api/users/{id}/events` | Add and list busy time | 201 / 200 |
| `GET /api/load/cpu?ms=50` | Burns CPU for 50 ms. **Only exists when `ENABLE_LOAD_ENDPOINTS=true`.** Used for the control experiment. | 200 |
| `GET /health` | Liveness: is the process alive? | 200 |
| `GET /ready` | Readiness: can it reach the database? | 200, 503 |
| `GET /metrics` | Prometheus metrics | 200 |

Example:

```bash
# when are user 1 and user 2 both free this week? (use a date that is today or later)
curl "http://localhost:8000/api/availability?user_id=1&viewer_id=2&week_start=2026-11-16"

# user 2 books user 1 (pick a time from the list above)
curl -X POST http://localhost:8000/api/bookings -H 'content-type: application/json' \
  -d '{"host_id":1,"guest_id":2,"start_time":"2026-11-17T14:00:00","end_time":"2026-11-17T15:00:00"}'
# -> 201 the first time, 409 if either of them is busy then, 422 if the time is in the past

# user 2's calendar: meetings only, upcoming first
curl "http://localhost:8000/api/users/2/calendar?kind=bookings&start=2026-11-16T00:00:00"
```

### How conflict checking works

When a booking request arrives, the API runs these steps inside one database transaction:

1. **Reject the past.** A start time before "now" answers **422**.
2. **Lock both people's rows** (`SELECT ... FOR UPDATE`), always in id order. Other bookings involving either
   person now wait their turn. Locking in a fixed order means two requests can never wait on each other in a
   circle (a deadlock).
3. **Check both calendars** for overlap: the host's, then the guest's. Each check looks at that person's events
   and at every booking where they are host **or** guest. Two ranges overlap if
   `new_start < existing_end AND new_end > existing_start`. Back-to-back meetings (one ends at 15:00, the next
   starts at 15:00) do **not** overlap.
4. If either person is busy, roll back and answer **409**. Otherwise insert the booking, commit, answer **201**.

Because the check covers both people, one meeting blocks both calendars: nobody can book the host *or* the
guest at that time afterwards, and the guest cannot be in two meetings at once. The locks in step 2 prevent a
race: without them, two requests could both pass the check before either one saves.

`GET /api/availability?viewer_id=...` applies the same rule when listing slots, so you are never offered a time
that would be rejected with 409.

---

## Run it on your own machine

Needs Docker Desktop or Docker Engine.

```bash
docker compose up --build            # first run builds the images
docker compose exec api python seed.py     # in a second terminal: add test data
```

| URL | What |
| --- | --- |
| http://localhost:8080 | The web pages (Book a time / My calendar) |
| http://localhost:8000/docs | Interactive API docs |
| http://localhost:8000/metrics | Raw metrics |

Stop with `Ctrl+C`; `docker compose down -v` also deletes the database volume.

### The seed script

```bash
python seed.py                                # 50 people, 40 events each over 4 weeks, 2 weeks of history
python seed.py --users 200 --events-per-user 80
python seed.py --past-weeks 4 --bookings-per-user 8   # more history, more meetings per person
python seed.py --reset                        # wipe everything first
python seed.py --rename                       # only rename existing "User 12" style people, then exit
```

What it creates:
- People with random first and last names ("Alex Chen", "Bob Silva", ...) and matching emails. Names are unique;
  if you ask for more people than there are name combinations (2,000), a number is added.
- Busy events spread over the past weeks and the coming weeks, so there is **history** to look at.
  `--events-per-user` is the number for the coming `--weeks`; history gets the same density.
- Meetings between pairs of people, in the past and the future. Each one fits into **both** people's calendars,
  exactly like the API enforces, so the sample data never contains a double-booked person.

It uses a fixed random seed, so every run creates identical data. That matters for experiments: all policies
face the same database. More events per user means more work per availability query; decide on one size
and keep it for all runs.

---

## Run the tests

```bash
cd api
pip install -r requirements-dev.txt
python -m pytest -q
```

45 tests cover:
- the slot logic (empty week, busy time, 30/60-minute slots, touching edges);
- **past times**: past slots are hidden, today only shows times from now on, booking the past is rejected;
- **bookings blocking both calendars**: the booking disappears from the host's *and* the guest's availability,
  a third person cannot book either of them, and the guest cannot be in two meetings at once;
- double booking, partial overlap, back-to-back bookings, booking over the host's or the guest's event,
  unknown users, booking yourself, invalid times, timezone conversion;
- **the personal calendar**: events and meetings in order, both people see the same meeting, a one-week window,
  upcoming and history lists, kind/order/paging options;
- the seed script (real names, unique emails, history and future meetings, nobody double-booked, rename);
- the metrics output and the "old database" check.

They run on an in-memory SQLite database with a **frozen clock** (see `app/clock.py`), so no PostgreSQL is
needed and the tests give the same result on any day.

---

## Deploy to Kubernetes

### 0. Enable Kubernetes & Free Ports
**Docker Desktop:**
1. Docker Desktop → Settings → Kubernetes → Enable Kubernetes → Apply & restart→ verify: kubectl get nodes            # should show docker-desktop  Ready
2. Make sure that the ports were free especially if you tested on single docker container only.

```bash
docker compose down
ss -tlnp | grep -E ':(8080|8000)\b'    # prints nothing = free
docker ps                               # no scheduling-app-* containers
```

### 1. Build and push the images

```bash
docker login                                          # Docker Hub (or ECR login instead)
docker build -t yourusername/scheduling-api:v1      ./api
docker build -t yourusername/scheduling-frontend:v1 ./frontend
docker push yourusername/scheduling-api:v1
docker push yourusername/scheduling-frontend:v1
```

Then replace `yourusername/scheduling-api:v1` in `k8s/20-api.yaml` and
`yourusername/scheduling-frontend:v1` in `k8s/30-frontend.yaml` with your docker username (you can confirm by `docker images | grep -i scheduling`).``


### 2. Create the namespace and the database secret

The password is **not** stored in the repository. You create the Secret by hand:

```bash
kubectl apply -f k8s/00-namespace.yaml
kubectl -n scheduling create secret generic db-credentials \
  --from-literal=POSTGRES_PASSWORD='pick-a-password' \
  --from-literal=DATABASE_URL='postgresql+psycopg2://scheduler:pick-a-password@db:5432/scheduling'
```

If the password contains special characters (`@`, `/`, `:`), URL-encode them inside `DATABASE_URL`.

### 3. Apply everything and add test data

```bash
kubectl apply -f k8s/                  # applies 00 to 50; the "optional" folder is not included
kubectl -n scheduling get pods -w      # wait until all pods are Running and Ready
kubectl -n scheduling exec deploy/api -- python seed.py --users 200 --events-per-user 80
```

### 4. Reach it

```bash
kubectl -n scheduling port-forward svc/frontend 8080:80    # web page at http://localhost:8080
kubectl -n scheduling port-forward svc/api 8000:8000       # API at http://localhost:8000
```

For load tests you want the real path through the Ingress. Install an ingress controller (for example
ingress-nginx), check `ingressClassName` in `k8s/40-ingress.yaml`, and use the Ingress address.
