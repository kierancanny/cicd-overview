## Table of Contents
- [GitHub Repos](#github-repos)
- [Assumptions/Notes](#assumptionsnotes)
- [Repo Structure](#repo-structure)
- [Helm Configuration](#helm-configuration)
- [Process/Flow](#processflow)
  - [CI Workflow](#ci-workflow)
  - [CI Pipeline Overview](#ci-pipeline-overview)
  - [CD Workflow](#cd-workflow)
  - [CD Promote Pipeline Overview](#cd-promote-pipeline-overview)
  - [CD Deploy Pipeline Overview](#cd-deploy-pipeline-overview)
- [Tracking Deployments/Versions](#tracking-deploymentsversions)
- [Failure Handling, Rollback & Risks](#failure-handling-rollback--risks)
- [Example Secret](#example-secret)
- [Testing Process](#testing-processes)
- [Use of AI/Coding Agents](#use-of-aicoding-agents)

## GitHub Repos
These are links to the repos used in this workflow

- [Front End Service](https://github.com/kierancanny/cicd-frontend)
- [Back End Service](https://github.com/kierancanny/cicd-backend)
- [Helm Charts](https://github.com/kierancanny/helm-charts)
- [Service Configs for Deployment](https://github.com/kierancanny/service-configs)
- [Docker/Containerfile Standards](https://github.com/kierancanny/docker-standards)

## Assumptions/Notes
- The CI/CD process is split into 3 actions/pipelines
  - CI Pipeline – multibranch pipeline building/validating code for PR and main branches
  - CD Promote – pipeline to promote versioned containers through environments
  - CD Deploy – pipeline to deploy versioned service/app to EKS cluster
- All pipelines are represented as Jenkinsfiles within the repos, in a “live” environment these would be Shared Libraries/Pipelines, the same also applies to processes/scripts within the pipelines. These would be maintained as common reusable components rather than separate/duplicate code in each Jenkinsfile.
- For code maintenance/storage we’re following a Multi repo approach – that is a separate repo for each workload/project to allow for individual lifecycle management of those workloads.
- For clarity, all GitHub repos have the same name as the workloads they are deploying.
- The process will use semantic versioning for builds/artifacts. The version is tagged to the repo and tied to the commit as part of the CI process. Any version from the CI pipeline will also include a message/tag for `GLU-CI`
- We’re following a feature branch workflow; any new development work must be merged to the main branch via a Pull Request. Only builds from the main branch can be deployed to develop and then subsequently promoted through the environments to Production.
- Pipelines are running on Jenkins using a Multibranch pipeline configuration for CI processes.
- Making use of Artifactory as a source for build dependencies, making use of its functionality to flag/block vulnerable dependencies
- Use/maintain Dockerfile/Containerfile for each tech stack e.g. Python, NodeJS, Maven, etc, keeps centralized control of the container images.
- The base images for the container Image will be `distroless` – if deemed suitable – this approach will give a few key benefits
  - Smaller attack surface
  - Fewer CVEs
  - Smaller image footprint
- Workloads are hosted on EKS with separate domain/namespaces, with the container images being pulled from environment specific ECR repos in the same AWS region as the ECR. It is assumed EU-West-1 is the region, though logic can be added to make this configurable.
- ECR naming convention will be as follows –  {aws-account-id}.dkr.ecr.{region}.amazonaws.com/{env}/{domain}/{serviceName}
  - `aws-account-id` – the AWS account ID number for the environment
  - `region` – AWS region being used, default assumption is eu-west-1
  - `env` – the environment name/label e.g. dev, qa, stage, prod, etc. In the case of PR/snapshot builds ‘sandbox’ can be used
  - `domain` – the domain/namespace grouping for the workload
  - `serviceName` – the name of the service/workload
- EKS structure will mimic the account/environment structure, ideally dev, qa, stage, prod, etc. If more than 1 environment shares the same AWS account then a single EKS cluster can still be used, we can/would prefix the namespace names with the environment e.g. dev-prototype, qa-prototype. In the case of snapshot/PR deployments, the target EKS cluster would be the dev cluster, to sandbox- namespaces.
- Helm properties for the Service/Workload are maintained in a separate repo, so properties can be updated without the need to create a new deployment.
- PostgreSQL database is hosted in RDS.
- AWS resources e.g. IAM roles, policies, ECR repos, etc will be created/managed by Terraform

## Repo Structure
A standard repo structure should be in place to ensure the correct configurations files and code locations are in place to enable a Share Pipeline library to be used.

At a high-level the following structure would be in place for each repo to handle CI and CD configuration for the CI and CD pipelines.

```
| devops-configs/ 
├── cd-config/ 
│   ├── dev/ 
│   │   └── cd.yaml 
│   ├── prod/ 
│   │   └── cd.yaml 
│   ├── qa/ 
│   │   └── cd.yaml 
│   └── stage/
│       └── cd.yaml
└── ci-config/
     └── ci.yaml
```

## Helm Configuration

The helm configuration for each service is maintained in a separate repo, under a services directory, with a sub directory for each domain and service. 

This configuration can be used to set any secrets, number of pods to run, CPU/Memory requirements, Liveness and/or Readiness probes, etc. 

Configuration can be maintained/updated without needing to create a new release version.

This Helm configuration repo also contains a mapping file used to map the domains and services on the EKS cluster to be managed by Istio.

```
| services/
├── ${domain}/
│   ├── ${serviceName}/ 
│   │   └── values.yaml
│   │   └── values-dev.yaml
│   │   └── values-prod.yaml
│   ├── ${new-serviceName}/
│   │   └── values.yaml
└── ${new-domain}/
│   ├── ${new-serviceName}/ 
│   │   └── values.yaml
| istio
└── mapping.yaml
```

## Process/Flow

In this demo there is a clear break between the CI process and the CD process, the CD process then being made up of 2 pipelines, the first being artifact/image promotion and the second being deployment.

### CI Workflow

1. Pull Request Creation – code can only be merged to the main branch via a PR. Other requirements such as number of approvers, etc should be specified in a ruleset within the GitHub organization.
2. PR Pipeline run – Pipeline triggered on creation of or updates to a Pull Request. 
3. PR Merge – Upon successful completion of PR pipeline and required approvals/checks on GitHub PR  
4. Main Pipeline run – Pipeline triggered on merge to main branch or manual trigger through UI. The output of this step will be a deployable container image that be promoted through the tiers for deployment.

![CI Workflow](/images/ci-pipeline.jpg)

### CI Pipeline Overview

| **Stage** | **Stage** **Overview** | **PR** | **Main** |
| --- | --- | --- | --- |
| Check Out | Checkout code from source branch | :green_square: | :green_square: |
| Initialize | Set properties for pipeline and possible deploy actions from the downloaded code, load the CI config file (./devops-configs/ci-config/ci.yaml) to be used through the pipeline run. | :green_square: | :green_square: |
| Set Version | From Git tags in the git repo, establish the new version. In case of PR pipeline, the version will include the Git commit and ‘-SNAPSHOT’ | :green_square: | :green_square: |
| Code Build/Testing | This can compromise multiple stages, Code Quality, Linting, Security testing, etc depending on the technology stack | :green_square: | :green_square: |
| Build, Scan, Push Container Image | This stage will clone the specific Dockerfile/Containerfile for the defined technology pattern/stack and then build the image.If this is a main branch build or the workload CI properties have set ‘deploySnapshots’ as true, then the image will be pushed to the ECR | :green_square: | :green_square: |
| Tag Version | Set updated Version tag for GitHub repo matching artifact/container created. | :red_square: | :green_square: |
| Deploy | If the PR has set ‘deploySnapshots’ as true then this stage will run, deploying the PR image to a Sandbox namespace. | :orange_square: | :green_square: |

:green_square: - Runs by default. :orange_square: - Conditional Stage, runs based on config. :red_square: - Does not run

### CD Workflow

1. Deployment to Sandbox or Development – this process is triggered at the end of a PR or Main CI pipeline; it runs as a separate process.
2. Promote to target upper environments – Promotion of artifacts/images should be ‘chained’, process will promote from a lower environment to the target environment as way to ensure no environments are missed e.g. `dev --> qa --> stage --> production`, or whatever the equivalent environment structure is.
3. Deployment to target upper environments – this process can be run separately or as a follow-on step from a promotion.

![CD Workflow](/images/cd-pipeline.jpg)

### CD Promote Pipeline Overview

**Parameters**

- **SERVICE** – Domain and Service to be promoted
- **VERSION** – Version of the Service to be promoted
- **ENV** – Environment to promote to
- **CHANGE** – If Prod, track the approved Change ticket
- **DEPLOY** – true/false (checkbox), to set whether to run deployment pipeline after promotion

| **Stage** | **Stage** **Overview** |  |
| --- | --- | --- |
| Initialize | Checkout code from ‘main’ branch to set properties for CD promote process. Assumes Role and set Profile for the source and target AWS accounts on promotion of container.Loads the CI config file (./devops-configs/ci-config/ci.yaml) to be used through the pipeline run.Loads the CD config file(s) from (./devops-configs/cd-config/${ENV}/cd.yaml), to get properties for the target environment.Also loads the previous environment config for the Check ECR Image stage, based on the target environment properties. | :green_square: |
| Check ECR Image | Checks source ECR repo to ensure the container version is present. If it is not present, then the pipeline will error | :green_square: |
| Promote ECR Image | If checks pass then this stage will pull the container image, tag it and push it to the target ECR repo. | :green_square: |
| Deploy | Will trigger associated deploy pipeline for Service, with specified Version and Environment.This stage is conditional on whether ‘DEPLOY’ parameter has been checked. | :orange_square: |

:green_square: - Runs by default. :orange_square: - Conditional Stage, runs based on config.

### CD Deploy Pipeline Overview

**Parameters**
- **SERVICE** – Domain and Service to be promoted
- **VERSION** – Version of the Service to be promoted
- **ENV** – Environment to promote to
- **CHANGE** – If Prod, track the approved Change ticket

| **Stage** | **Stage** **Overview** |  |
| --- | --- | --- |
| Initialize | Checkout code from ‘main’ branch to set properties for CD process. Assumes Role and set Profile for the target AWS environment.Loads the CI config file (./devops-configs/ci-config/ci.yaml) to be used through the pipeline run.Loads the CD config file(s) from (./devops-configs/cd-config/${ENV}/cd.yaml), to get properties for the target environment. | :green_square: |
| Check ECR Image | Checks source ECR repo to ensure the container version is present. If it is not present, then the pipeline will error | :green_square: |
| Clone External Helm Repos | Clone Helm config repo and Service properties for Helm deployment | :green_square: |
| Set Kube Config | Update Kubeconfig for target environment EKS cluster. | :green_square: |
| Istio Deploy | Configures the Istio Ingress Gateway to allow traffic to the services | :green_square: |
| Database Migration | Conditional Stage, if the Service properties for migration enabled is ‘true’If the environment is Prod then it will create a snapshot of the RDS instance before running the migration SQL. | :orange_square: |
| Helm Deploy | Runs ‘Helm Lint’ and ‘Helm Upgrade’ to install deploy the service | :green_square: |

:green_square: - Runs by default. :orange_square: - Conditional Stage, runs based on config.

## Tracking Deployments/Versions

The process doesn’t use mutable tags such as ‘LATEST’ so a number of approaches can be used to check the deployed version in an environment.

1. Check the deployed version in EKS, run the following command:
```bash
kubectl get deployments \
  -n <env>-<domain> \
  -o custom-columns="SERVICE:.metadata.name,VERSION:.metadata.labels.app\.kubernetes\.io/version,IMAGE:.spec.template.spec.containers[*].image"
```
2. Check the Health endpoint, for each service developers can check /health endpoint, should return something similar to 
```json
{
  "status": "operational",
  "frontend": {
    "runtime": "Node.js",
    "version": "1.2.0"
  },
  "backend": {
    "status": "healthy",
    "version": "1.4.0"
  }
}
```
3. Check the deploy pipeline runs for latest pipeline runs to a specific environment.
4. In some projects I’ve also used Parameter Store as an external resource/config to maintain the latest Version value as a reference for any DR issues, to give a manifest/record of the last environment state.

## Failure Handling, Rollback & Risks

### Failure Detection & Automated Rollback
1. **Kubernetes Zero-Downtime Rolling Updates & Probes:**
   - Deployments are configured with `RollingUpdate` (`maxSurge: 1`, `maxUnavailable: 0`) alongside HTTP `readinessProbe` and `livenessProbe` checks against `/health`. New pods do not receive traffic until they report healthy, and old pods are not terminated until replacement pods are ready.
2. **Helm Atomic Rollback:**
   - All `helm upgrade --install` stages in the CD Deploy pipeline execute with `--atomic --timeout 5m0s`. If a deployment or migration job fails to become healthy within the timeout window, Helm automatically rolls the release back to the last successful revision.
3. **Manual / On-Demand Version Rollback:**
   - Because container images are immutable and version-tagged in each environment's ECR repository, rolling back after a release is also possible by re-running the **CD Deploy** pipeline with the previous known-good `VERSION` parameter, or via `helm rollback <service> <revision> -n <env>-<domain>`.

### Database Migration Failure & Recovery
1. **Transactional SQL Execution:**
   - In `migrate.py`, each SQL migration file executes within a database transaction alongside its `schema_migrations` tracking record. If any statement fails, `conn.rollback()` is triggered immediately, leaving the database schema in a consistent state and exiting with a non-zero code to halt the pipeline before the application deployment stage runs.
2. **Pre-Deploy RDS Snapshots in Production:**
   - Prior to running database migrations in `prod`, the CD Deploy pipeline triggers `aws rds create-db-snapshot` and waits for `db-snapshot-available`. This guarantees a point-in-time recovery point before any schema change is applied.
3. **Expand-and-Contract Migration Pattern:**
   - To ensure application rollbacks remain safe after a migration has run, schema changes should follow an expand-and-contract (backward-compatible) pattern—e.g. adding nullable columns or new tables first (`V2__add_loyalty_tier_column.sql`), and deferring destructive drops/renames to a subsequent release.

## Example Secret

Secret has been configured as a JSON object to be loaded and then parsed in the Python script for the migration.

```json
{
  "host": "cicd-backend-dev.cluster-xxxx.eu-west-1.rds.amazonaws.com",
  "port": "5432",
  "dbname": "glu_app",
  "username": "backend_app",
  "password": "YourStrongPassword123!"
}
```

## Testing Processes

### Container Build

1. Clone [Back End Service](https://github.com/kierancanny/cicd-backend) repo
2. Go to repo and create a folder called `container-config`
3. Clone [Docker/Containerfile Standards](https://github.com/kierancanny/docker-standards) repo
4. Copy `python3/Containerfile` into `container-config` directory
5. Run following command from workspace of `cicd-backend` repo to build container image.
```bash
DOCKER_BUILDKIT=1 docker buildx build \
    -t cicd-backend:{VERSION} \
    -f container-config/python3/Containerfile \
    --progress=plain .
```
6. You can specify the `{VERSION}` tag for testing.

Note: The Container file can be updated to run the build without reference to Artifactory for dependencies

### Security Testing/Linting

Overview on testing steps, apps being used - these are all Open Source.

1. Gitleaks - Scans the repository for any hardcoded secrets, API keys, or credentials.
2. Flake8 - Checks Python code for syntax errors, undefined names, lint errors.
3. Bandit - Python, analyzes for security vulnerabilities.
4. Semgrep - Node, analyzes for security vulnerabilities and dangerous coding patterns.
5. Pip-Audit - Python, audits Python packages in `requirements.txt` against known CVEs.
6. NPM Audit - Node, audits `package-lock.json` against the GitHub Advisory Database for known security vulnerabilities.
7. Hadolint - Lints the standardized Containerfile (cloned from docker-standards) for Dockerfile best practices and security misconfigurations.
8. Trivy - Scans the built container image OS packages and application layers for HIGH and CRITICAL CVEs with available fixes, blocking the ECR push if any are detected.

### Security Testing/Linting Locally

The Testing Stages from the CI pipelines can be ran locally.

1. This is configured for either `python3` or `node22` as the technology patterns/stacks being supported. These values can be used in running the scanning script.
2. Copy [./testing/run_security_scans_check.sh](./testing/run_security_scans_check.sh) to the workspace directory of the app repo.
3. You can run the script with the following options
    - `--install-only`- Only install the scanning tools; do not run scans
    - `--scan-only`- Only run scans (assumes tools are already installed)
    - `--with-images` - Also build local Docker image and scan it with Trivy
    - `-h, --help` - Show this help message
4. You can pass `{tech}` or `--tech {tech}` as options as well
5. The script will output reports - security_scan_report_`{tech}`.html and security_scan_report_`{tech}`.cmd - for review.
6. The `run_security_scans_check.sh` and report files are added to the `.gitignore` as they should not be updated to the repo.
7. Use of `pre-commit` and `pre-push` checks in `cicd-backend` repo to run checks as part of committing code to the repo. Developers can skip these using `--no-verify` in either the `git commit` or `git push` commands.

## Use of AI/Coding Agents

Over my career (in the last 18 months to 2 years) I have worked with Amazon Q and CoPilot as a plugin/inline editor within VS Code.

In this project, I have used Google Gemini (Antigravity plugin) to extend the functionality of the `run_security_scans_check.sh` to go from running the suite of testing applications, to install the applications and create the output reports.

As a follow on from this configuration and as an example of `Shifting Left` I also used AI to speed up adding the `pre-commit` and `pre-push` configurations to run the checks to the `cicd-backend` repo to illustrate how they can be used.
