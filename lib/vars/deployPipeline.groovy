/**
 * The deploy pipeline. Called from whatever app and follows that app's deploy.yaml
 */
void call() {
  def config = loadDeployConfig()
  def deployment = [:]

  pipeline {
    agent any

    options {
      disableConcurrentBuilds()
      timeout(time: 30, unit: "MINUTES")
      buildDiscarder(logRotator(numToKeepStr: "100"))
    }

    parameters {
      choice(name: "ENVIRONMENT", choices: config.environments.keySet() as List, description: "Where to deploy")
      booleanParam(name: "BUILD_IMAGES", defaultValue: true, description: "Build and push new images?")
      booleanParam(name: "CONFIRM_TESTED", defaultValue: false, description: "I have run the tests locally")
      booleanParam(name: "TAKE_BACKUP", defaultValue: true, description: "Back up the db first")
      string(name: "TAG", defaultValue: "", description: "Image tag to deploy. Empty means the current commit.")
    }

    stages {
      stage("Check") {
        steps {
          script {
            deployment.stage = env.STAGE_NAME
            deployment.putAll(checkDeploy(config))
            recordDeploy(config, deployment, "started")
          }
        }
      }

      stage("Build") {
        when { expression { params.BUILD_IMAGES } }
        steps {
          script { deployment.stage = env.STAGE_NAME }
          buildImages(config, deployment)
        }
      }

      stage("Push") {
        when { expression { params.BUILD_IMAGES } }
        steps {
          script { deployment.stage = env.STAGE_NAME }
          pushImages(config, deployment)
        }
      }

      stage("Prepare VPS") {
        steps {
          script {
            deployment.stage = env.STAGE_NAME
            deployment.vpsTouched = true
          }
          prepareVPS(config, deployment)
        }
      }

      stage("Backup") {
        when { expression { deployment.environment.backup == true && params.TAKE_BACKUP } }
        steps {
          script { deployment.stage = env.STAGE_NAME }
          runScriptOnVPS(deployment.environment, "backup-with-bur.sh", [
            APP_NAME: deployment.appName,
            DATABASE_SERVICE: config.database,
          ])
        }
      }

      stage("Database") {
        when { expression { config.database != null } }
        steps {
          script {
            deployment.stage = env.STAGE_NAME
            if (config.rollout != null) {
              // A rollout app keeps serving, so the database must never be recreated under it.
              runOnVPS(deployment.environment, "docker compose up --detach --wait --no-recreate ${config.database}")
            } else {
              runOnVPS(deployment.environment, "docker compose up --detach --wait ${config.database}")
            }
          }
        }
      }

      stage("Restore") {
        when { expression { deployment.environment.restoreFrom != null } }
        steps {
          script { deployment.stage = env.STAGE_NAME }
          restoreFromBur(config, deployment)
        }
      }

      stage("Migrate") {
        when { expression { config.migrate != null } }
        steps {
          script {
            deployment.stage = env.STAGE_NAME
            deployment.migrationsBefore = countMigrations(config, deployment)
            if (config.rollout != null) {
              // The old copy keeps serving, so the migration must not start or recreate anything it depends on.
              runOnVPS(deployment.environment, "docker compose run --rm --no-deps ${config.migrate}")
            } else {
              runOnVPS(deployment.environment, "docker compose run --rm ${config.migrate}")
            }
          }
        }
      }

      stage("Start") {
        steps {
          script {
            deployment.stage = env.STAGE_NAME
            // Apps without a migrate service migrate as they start.
            if (config.migrate == null) deployment.migrationsBefore = countMigrations(config, deployment)
            // A first deploy has no copy to swap, so it takes the normal path.
            if (config.rollout != null && !rolloutApp.hasRunningCopy(config, deployment)) deployment.noRunningCopy = true

            if (rolloutApp.swapsCopies(config, deployment)) {
              rolloutApp.startOtherServices(config, deployment)
              rolloutApp(config, deployment, "swap")
              deployment.swapped = true
            } else {
              runOnVPS(deployment.environment, "docker compose up --detach --wait --wait-timeout 300 --remove-orphans")
            }
          }
        }
      }

      stage("Verify") {
        // A swap checks the public address itself, before it removes the old copy.
        when { expression { deployment.environment.domain != null && !deployment.swapped } }
        steps {
          script { deployment.stage = env.STAGE_NAME }
          verifyApp(config, deployment)
        }
      }
    }

    post {
      success {
        echo "Deployed ${deployment.tag} to ${deployment.environmentName}."
        script {
          def fileNames = []
          for (file in config.files) {
            fileNames.add(file.tokenize("/").last())
          }
          try {
            runScriptOnVPS(deployment.environment, "snapshot-deploy.sh", [FILES: fileNames.join(",")])
          } catch (error) {
            echo "Saving this deploy for rollback failed, so a failed deploy cannot roll back to it. ${error.message}"
          }

          // Pruning waits until the deploy is proven, so the old images are
          // still there if it fails. A failed prune does not fail the deploy.
          try {
            runOnVPS(deployment.environment, "docker image prune --all --force --filter until=168h")
          } catch (error) {
            echo "Image prune failed. The deploy itself worked. ${error.message}"
          }
        }
      }
      failure {
        echo "The deploy failed, check the logs."
      }
      unsuccessful {
        script {
          try {
            rollback(config, deployment)
          } catch (error) {
            echo "NOT rolled back: the rollback itself failed. ${error.message}"
          }
        }
      }
      // Runs last, after any rollback, so the record says how the deploy ended
      cleanup {
        recordDeploy(config, deployment, "finished")
      }
    }
  }
}