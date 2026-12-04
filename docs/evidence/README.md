# AWS evidence (staging, ap-southeast-1)

Recorded on 2026-12-04 in a temporary AWS account. All resources were removed afterwards (see Cleanup).

## Terraform

| File | What it shows |
|---|---|
| [terraform-plan-staging.txt](terraform-plan-staging.txt) | Clean plan: **11 to add, 0 to change, 0 to destroy** |
| [terraform-apply-staging.txt](terraform-apply-staging.txt) | Successful apply and outputs (instance id, URL, deploy role, log group) |
| [terraform-plan-production.txt](terraform-plan-production.txt) | The same code with `envs/production.tfvars`: t3.small, 30-day logs. Planned only, not applied. |

State is kept in `s3://devops-task-tfstate-<account>/devops-task/<env>/terraform.tfstate`, with S3 native locking (`use_lockfile`).

## CI/CD runs (GitHub Actions)

| Run | Result |
|---|---|
| [Release #47278310203](https://github.com/sajedul5/devops-assessment-task/actions/runs/47278310203) | push to `main` → CI gates → multi-arch build → GHCR → **deploy to staging via OIDC + SSM → smoke test: success** |
| [Deploy #47278436484](https://github.com/sajedul5/devops-assessment-task/actions/runs/47278436484) | manual deploy of `sha-31e1b11`: success |
| [Deploy #47278536531](https://github.com/sajedul5/devops-assessment-task/actions/runs/47278536531) | manual **rollback** (`image=rollback`) to the previous image: success |
| [Deploy #47277893051](https://github.com/sajedul5/devops-assessment-task/actions/runs/47277893051) | first attempt, **failed** at `AssumeRoleWithWebIdentity`. GitHub sends the immutable OIDC subject (`repo:owner@id/repo@id:…`), but the role trusted the name-based one. Fixed in #9. |

Excerpt from the release run's deploy job:

```text
Authenticated as assumedRoleId AROA…:gha-47278310203
[deploy] 06:12:36 deploying ghcr.io/sajedul5/devops-assessment-task:sha-1fd2daa (current: …:1.0.0)
[deploy] 06:12:40 health check passed after 2 attempt(s)
[deploy] 06:12:40 SUCCESS: ghcr.io/sajedul5/devops-assessment-task:sha-1fd2daa is live
smoke test passed (attempt 1): {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}
```

## On the instance

| File | What it shows |
|---|---|
| [ec2-host-check.txt](ec2-host-check.txt) | Checked through SSM (no SSH): the container runs as non-root with a read-only filesystem, the `awslogs` driver and a 256 MB limit. `system-health.timer` is active and has written its first health entry. Cloud-init finished in 87 s. |
| [ec2-auto-rollback.txt](ec2-auto-rollback.txt) | Deploying an image that crashes on start: the health check fails, the previous container is restored and healthy within ~2 s, and the script exits with code 1. |
| [cloudwatch-logs.txt](cloudwatch-logs.txt) | App JSON logs in CloudWatch Logs; the log group keeps them for 7 days (client IP masked). |

## Incident found during testing

The first auto-rollback test ran at the same time as the release workflow's staging deploy. The second deploy's `docker rm -f app-previous` deleted the first deploy's rollback target, and the app was down for about 1 minute. GitHub concurrency groups don't cover manual SSM runs, so `deploy-app.sh` now holds a host-level `flock` while it deploys (#10). The clean re-test is in `ec2-auto-rollback.txt`.

## Cleanup

Done by the repo owner after the evidence was recorded:

1. Ran Terraform's destroy for `envs/staging.tfvars`, which removed the 11 staging resources.
2. Emptied every object version in the versioned state bucket, then deleted the bucket.
