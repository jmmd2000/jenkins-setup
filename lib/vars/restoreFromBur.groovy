/**
 * Runs the Restore stage. Copies the age identity to the VPS's memory-backed /dev/shm, restores the newest bur backup of the source app into this environment, and deletes the identity again.
 *
 * @param config the settings from deploy.yaml
 * @param deployment what this build deploys, from checkDeploy
 */
void call(Map config, Map deployment) {
  def identityFile = "/dev/shm/bur-identity-${config.app}-${env.BUILD_NUMBER}"

  withCredentials([file(credentialsId: "bur-identity", variable: "IDENTITY")]) {
    sshagent(["vps-ssh"]) {
      withEnv(["VPS=${env.VPS_USER}@${env.VPS_HOST}", "IDENTITY_FILE=${identityFile}"]) {
        try {
          sh 'ssh -o BatchMode=yes -o ServerAliveInterval=30 "$VPS" "umask 077 && cat > $IDENTITY_FILE" < "$IDENTITY"'
          runScriptOnVPS(deployment.environment, "restore-from-bur.sh", [
            DEPLOY_ENV: deployment.environmentName,
            DATABASE_SERVICE: config.database,
            SOURCE_APP: deployment.environment.restoreFrom,
            IDENTITY_FILE: identityFile,
          ])
        } finally {
          sh 'ssh -o BatchMode=yes -o ServerAliveInterval=30 "$VPS" "rm -f $IDENTITY_FILE"'
        }
      }
    }
  }
}
