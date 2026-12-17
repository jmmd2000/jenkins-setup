# deploy library

A Jenkins shared library that deploys an app to the VPS. Each app defines config in a `deploy.yaml`, and the library runs the same stages for every app.

## Use it in an app

Add two files to the app repo.

`Jenkinsfile`:

```groovy
// Deploy stages: Check, Build, Push, Prepare VPS, Backup, Database, Restore, Migrate, Start, Verify
@Library("deploy") _
deployPipeline()
```

`deploy.yaml`, for example:

```yaml
app: album-reviews
images:
  - name: album-api
    dockerfile: apps/api/Dockerfile
    buildArgs:
      GIT_SHA: "{tag}"
      GIT_MESSAGE_B64: "{commitMessageBase64}"
      BUILT_AT: "{builtAt}"
  - name: album-web
    dockerfile: apps/web/Dockerfile
files: [docker-compose.yml]
database: db
migrate: migrate
healthcheck: /api/health
environments:
  staging:
    dir: /home/james/album-review/staging
    domain: staging.jamesreviewsmusic.com
    envCredential: album-env-staging
    restoreFrom: album-reviews-production
  production:
    dir: /home/james/album-review/prod
    domain: jamesreviewsmusic.com
    envCredential: album-env-prod
    backup: true
```

## deploy.yaml

The Check stage reads the file and lists every mistake in it, including unknown keys.

| Key            | Needed | What it does                                                                                                          |
| -------------- | ------ | --------------------------------------------------------------------------------------------------------------------- |
| `app`          | yes    | The app name. With the environment it makes `APP_NAME`, such as `album-reviews-production`.                           |
| `images`       | yes    | The images to build. Each has a `name`, a `dockerfile`, and optional `buildArgs` and `buildSecrets`.                  |
| `files`        | yes    | The files to copy to the deploy folder, such as the compose file. Each lands under its own file name.                 |
| `database`     | no     | The compose service of the database. Turns on the Database stage, and lets a rollback check for migrations.           |
| `migrate`      | no     | The compose service that runs migrations. Turns on the Migrate stage.                                                 |
| `rollout`      | no     | The compose service to swap without downtime. See [Rolling deploys](#rolling-deploys).                                |
| `healthcheck`  | no     | The path Verify asks for. The default is `/`.                                                                         |
| `environments` | yes    | One entry per place to deploy. The first one is the default on the build form.                                        |

Each environment:

| Key                  | Needed | What it does                                                                                                                                         |
| -------------------- | ------ | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `dir`                | yes    | The deploy folder on the VPS. Letters, digits, `.`, `_`, `-` and `/` only.                                                                           |
| `envCredential`      | yes    | The ID of the Jenkins **Secret file** credential that holds the app's `.env`.                                                                        |
| `domain`             | no     | The public domain. Turns on the Verify stage.                                                                                                        |
| `backup`             | no     | `true` backs the database up with bur (`bur backup --only <APP_NAME>`) before each deploy. Needs `database`.                                         |
| `restoreFrom`        | no     | An app bur backs up. Each deploy loads its newest backup into this environment's database. Not for a backed-up or `production` environment.          |

### Build args

`buildArgs` maps each build arg to a value in quotes. A value can use these placeholders:

| Placeholder             | Value                                                            |
| ----------------------- | ---------------------------------------------------------------- |
| `{tag}`                 | The image tag                                                    |
| `{commitMessageBase64}` | The commit subject, base64 encoded                               |
| `{builtAt}`             | The build time in UTC, such as `2026-10-09T19:48:12Z`            |
| `{domain}`              | The environment's domain. Every environment then needs a domain. |

### Build secrets

`buildSecrets` maps a secret name to the ID of a Jenkins **Secret text** credential. The Build stage gives each secret to `docker build`, and the Dockerfile reads it with a secret mount.

`deploy.yaml`:

```yaml
images:
  - name: album-web
    dockerfile: apps/web/Dockerfile
    buildArgs:
      GIT_SHA: "{tag}"
    buildSecrets:
      glitchtip_token: glitchtip-token
```

`Dockerfile`:

```dockerfile
ARG GIT_SHA
RUN --mount=type=secret,id=glitchtip_token,env=SENTRY_AUTH_TOKEN \
    ./upload-source-maps.sh "$GIT_SHA"
```

The secret never enters the image, its history or the build log. A secret name is lowercase letters, digits and underscores, and starts with a letter.

- Do not print the secret, and do not change it before you print it. Jenkins hides only the exact value.
- Docker caches a `RUN` step that uses a secret, like any other step. Pass a build arg that changes with each commit, such as `{tag}`, and use it in the step. The step then runs again for each new tag.
- A credential that does not exist fails the Build stage with `Could not find credentials entry with ID`.
- Any app can use any Secret text credential in this Jenkins. This is the same as `envCredential`.
- Only the Build stage uses the secrets. A deploy that reuses an existing tag builds nothing, so it does not run the step again.

### The .env file

Prepare VPS writes `.env` in the deploy folder. It holds the credential file, then these values:

- `IMAGE_TAG`
- `GITHUB_USER`
- `APP_NAME`
- `DOMAIN`, when the environment has a domain

If the credential file sets one of these, the deploy's value replaces it.

## Build parameters

| Parameter        | What it does                                                                          |
| ---------------- | ------------------------------------------------------------------------------------- |
| `ENVIRONMENT`    | Where to deploy, from `deploy.yaml`.                                                  |
| `BUILD_IMAGES`   | Build and push new images. Untick it to deploy a tag that is already in the registry. |
| `CONFIRM_TESTED` | Needed when building, to confirm the tests ran locally.                               |
| `TAKE_BACKUP`    | Runs the backup on environments with `backup: true`.                                  |
| `TAG`            | The image tag. Empty means the short hash of the current commit.                      |

## Stages

| Stage       | Runs when                        | What it does                                                                                                    |
| ----------- | -------------------------------- | --------------------------------------------------------------------------------------------------------------- |
| Check       | always                           | Checks `deploy.yaml`, the parameters and the files. When not building, checks that the images exist at the tag. |
| Build       | `BUILD_IMAGES`                   | Builds every image at the same time.                                                                            |
| Push        | `BUILD_IMAGES`                   | Pushes the images, then removes them and week-old build cache from the Jenkins PC.                              |
| Prepare VPS | always                           | Creates the deploy folder, copies the files, writes `.env` and pulls the images.                                |
| Backup      | `backup: true` and `TAKE_BACKUP` | Runs `bur backup --only <APP_NAME>`. Skips when the database isn't running yet. A failure stops the deploy.     |
| Database    | `database` is set                | Starts the database and waits until it is healthy.                                                              |
| Restore     | `restoreFrom` is set             | Stops the app, then restores the source app's newest bur backup under this environment's database name.         |
| Migrate     | `migrate` is set                 | Runs the migrate service once.                                                                                  |
| Start       | always                           | Starts the app and waits up to 5 minutes for it to be healthy.                                                  |
| Verify      | the environment has a `domain`   | Queries `https://<domain><healthcheck>` for a healthy response, up to 10 times, 6 seconds apart.                |

With `rollout`, Database, Migrate and Start run other commands, and Verify does not run after a swap. See [Rolling deploys](#rolling-deploys).

A deploy times out after 30 minutes. Jenkins keeps the last 100 builds of each job.

After a successful deploy, the library saves the deploy for rollback, then removes unused images more than a week old from the VPS.

## Rollback

An app with `rollout` has its own undo. See [Rolling deploys](#rolling-deploys).

After every successful deploy, the deploy folder keeps a copy of its files and `.env` in `.rollback/`. Only the deploy user can read it.

When a deploy fails, the library decides whether to put that copy back:

| The deploy failed                                  | What happens                                                                                          |
| -------------------------------------------------- | ----------------------------------------------------------------------------------------------------- |
| before Prepare VPS                                 | Nothing. The VPS has not changed.                                                                     |
| after Prepare VPS, and no migration ran            | Rollback. The last good files and `.env` go back, the app starts, and Verify runs on the old version. |
| after a migration ran                              | Nothing. The old version may not work with the new schema.                                            |
| before any deploy of the environment has succeeded | Nothing. There is no copy to put back yet.                                                            |

The build stays failed either way. The log ends with a line that starts with `ROLLED BACK` or `NOT rolled back`, and says why.

- **When the old version also fails Verify,** the problem is outside the code, such as Traefik or Cloudflare. The old version is left running.
- **When a migration ran,** fix the app and deploy again, or restore the database by hand. On environments with `backup: true`, the Backup stage took a backup before the deploy.
- **The migration check counts the rows in `drizzle.__drizzle_migrations`.** drizzle applies all pending migrations in one transaction, so an unchanged count means an unchanged schema. It needs `database` in `deploy.yaml`. An app with another migration tool needs its own check.
- **Verify on the old version uses the new `deploy.yaml`'s `healthcheck`.** If the new deploy only changed that path, the log blames something outside the code.

## Rolling deploys

`rollout: app` swaps the `app` service to the new version without dropping a request, where `app` is the compose service's name. An app without `rollout` deploys as before.

`rollout` needs `database`, `migrate`, `healthcheck`, and a `domain` in every environment. It takes one service.

### What a rolling deploy does

1. Database: `docker compose up --detach --wait --no-recreate <database>`. The database is never recreated.
2. Migrate: `docker compose run --rm --no-deps <migrate>`. The old version keeps serving.
3. Start: starts every other service except the migrate service with `docker compose up --detach --no-deps`, then runs `rollout.sh`:
   1. Starts a second copy of the service beside the old one, and writes down which is which in `.rollout-state`.
   2. Waits up to 2 minutes for the new copy to be healthy. While it waits, it prints a progress line about every 15 seconds.
   3. Drains the old copy: creates `/tmp/drain` in it, so its health check fails and Traefik stops sending it visitors. It keeps running.
   4. Asks `https://<domain><healthcheck>` through Traefik on the VPS until it gives the new commit 10 times in a row.
   5. Stops and removes the old copy.
4. Verify does not run. Step 3.4 checked the public address.

The first deploy of an environment has no copy to swap, so Start takes the normal path, and so does Verify. Database and Migrate still use the commands above.

The script never removes a copy before another copy is healthy. Two runs never overlap: a second run waits for the first.

### What the app must do

- Every migration works with the version already running.
- Two copies can run at once for a minute, and nothing runs twice because of it.
- `/health`, or the `healthcheck` path, answers JSON with `"gitSHA":"<tag>"`, the image tag being deployed, with no space after the colon.
- The container health check fails when `/tmp/drain` exists, runs every 5 seconds, and stops depending on the database once the app is up.
- It finishes open requests when told to stop, within 30 seconds.
- `/tmp` can be written to, and the image has `touch` and `rm`.
- One-off services can run again safely.
- The service has no fixed `container_name` and no host port. Nothing may rely on a container name such as `app-1`.
- The Traefik service has a sticky cookie, so a page and its scripts come from the same copy.

### When it fails

| Log line | What it means |
| --- | --- |
| `Waiting for <container>: <health>` | Progress. The script still waits for that copy, and prints this every 15 tries of a wait. |
| `FAILED: the new copy never became healthy` | The new copy was removed. Visitors never reached it. |
| `FAILED: the new copy did not start` | Compose could not start the new copy. It was removed. |
| `FAILED: the old copy did not drain` | The old copy kept its visitors. The new one was drained and removed. |
| `FAILED: the new copy failed the public check` | The old copy takes visitors again. The new one was drained and removed. |
| `UNDONE: the old copy serves alone.` | The undo worked. |
| `Expected one copy. Run the undo first.` | Two copies were running before the deploy. The rollback runs the undo. Deploy again after it. |
| `The running copy is not healthy.` | Nothing was changed. Fix the running copy, or deploy once without `rollout`. |
| `NEEDS A PERSON: ...` | The script stopped with both copies running, and the build fails. Find out which copy works, drain or stop the other with `docker exec <container> touch /tmp/drain` and `docker stop`, then delete `.rollout-state`. |

After a failed rolling deploy, the rollback runs the undo, then puts back the last good deploy's files from `.rollback/`. It never runs `docker compose up`, and it does not check for migrations, because the old copy never stopped. The log ends with `ROLLED BACK: the old copy serves alone, and the last good deploy's files are back.`, or with `NOT rolled back: the rollback itself failed.` after a `NEEDS A PERSON` line.

### A change that cannot be split

Some changes cannot work with the version already running, such as a migration the old version breaks on. Deploy that one with planned downtime:

1. Remove `rollout` from `deploy.yaml` and commit.
2. Stop the app on the VPS: `docker compose stop <service>` in the deploy folder.
3. Deploy. The normal path migrates, then starts the new version.
4. Put `rollout` back and commit. The next deploy swaps again.

## Shared settings

- `VPS_HOST`, `VPS_USER` and `GHCR_USER` come from `.env` in this repo. See the main README.
- The library uses two Jenkins credentials of its own: `github-ghcr` (username and token for the registry) and `vps-ssh` (the SSH key for the VPS). A `restoreFrom` environment also needs `bur-identity`, a **Secret file** holding the age private key. The Restore stage copies it to the VPS's memory-backed `/dev/shm` and deletes it when the stage ends. Each app adds its own: the Secret file for each `envCredential`, and the Secret text for each of its `buildSecrets`.
- Deploy records go to Lookout when `LOOKOUT_URL` is set in `.env` and the **Secret text** credential `lookout-deploy-token` exists. After setting `LOOKOUT_URL`, recreate the container with `docker compose up -d`: a restart doesn't load it. Each deploy sends one record after Check and one at the very end, after any rollback. A deploy that fails at Check sends only the end record. A failed send only logs a line, and never fails the deploy.
- The VPS needs this repo's SSH key in `authorized_keys`, and a `docker login ghcr.io`, once per server. Environments with `backup` or `restoreFrom` also need bur installed on the PATH that SSH commands use, such as `/usr/local/bin`, with its config at `~/.config/bur/bur.toml`.

## First runs

- **After the parameters change,** the first build stops with "The build parameters have changed". Jenkins only shows new parameters after a run reads them. Run the build again. This happens when a job first switches to the library, and when you rename an environment.

## Change the library

Jenkins loads the library from the `master` branch, so a change only applies once it is committed.

To try a change first:

1. Commit it on a branch.
2. In one app, change the Jenkinsfile to `@Library("deploy@my-branch") _`.
3. Run a staging deploy.
4. Merge the branch, and change the Jenkinsfile back.

The pre-commit hook runs the tests in `test/` whenever anything in `lib/` changes.

- Every `ssh` and `scp` the library runs has `-o BatchMode=yes -o ServerAliveInterval=30`. A new one needs both. A quiet connection from Jenkins's Docker network to the VPS is dropped without a word, and the client then waits forever. With keep-alives, a dead connection fails after three go unanswered, in about 90 seconds.
- A script that `runScriptOnVPS` reads with `returnOutput`, today only `count-migrations.sh`, must never print progress. The library reads all it prints as the result.

## Files

- `vars/`: the steps. `deployPipeline.groovy` is the pipeline, and each stage has its own file.
- `resources/deploy/`: the bash scripts the stages run.
- `test/`: bats tests for those scripts.
