/**
 * Runs rollout.sh on the VPS for the service that deploy.yaml names in rollout. A swap starts a second copy of the
 * service beside the running one, and removes the old copy only once the new one serves the new commit. An undo puts
 * the old copy back after a swap that failed or was cut off. Either one fails the step when it exits non-zero.
 *
 * @param config the settings from deploy.yaml
 * @param deployment what this build deploys, from checkDeploy
 * @param action "swap" or "undo"
 */
void call(Map config, Map deployment, String action) {
  def domain = deployment.environment.domain
  // Asks Traefik on the VPS directly, by the site's name, so Cloudflare never sees the check.
  def values = [
    ACTION: action,
    SERVICE: config.rollout,
    HEALTH_URL: "https://${domain}${config.healthcheck}",
    RESOLVE: "${domain}:443:127.0.0.1",
  ]

  if (action == "swap") {
    // The tag goes into the command text, and nothing else checks a TAG parameter.
    if (!(deployment.tag ==~ /[A-Za-z0-9._-]+/)) error("The tag ${deployment.tag} must be letters, digits, ., _ and - to deploy with rollout.")
    values.COMMIT = deployment.tag
  }

  runScriptOnVPS(deployment.environment, "rollout.sh", values)
}

/**
 * Says whether the deploy swaps copies. It does unless the Start stage found no running copy, as on a first deploy,
 * and took the normal path.
 *
 * @param config the settings from deploy.yaml
 * @param deployment what this build deploys, with the flags the stages set
 */
boolean swapsCopies(Map config, Map deployment) {
  return config.rollout != null && deployment.noRunningCopy != true
}

/**
 * Starts every service except the rollout service, the database and the migrate service, such as a worker, with its new
 * version. The Migrate stage has already run the migrate service.
 *
 * @param config the settings from deploy.yaml
 * @param deployment what this build deploys, from checkDeploy
 */
void startOtherServices(Map config, Map deployment) {
  // xargs -r skips the up when no other service is left, because an up with no names would recreate every service.
  runOnVPS(deployment.environment, "docker compose config --services | grep -vx -e ${config.rollout} -e ${config.database} -e ${config.migrate} | xargs -r docker compose up --detach --no-deps")
}

/**
 * Says whether the rollout service has a running copy on the VPS.
 *
 * @param config the settings from deploy.yaml
 * @param deployment what this build deploys, from checkDeploy
 */
boolean hasRunningCopy(Map config, Map deployment) {
  def copies = sshagent(["vps-ssh"]) {
    withEnv(["VPS=${env.VPS_USER}@${env.VPS_HOST}", "DEPLOY_DIR=${deployment.environment.dir}", "SERVICE=${config.rollout}"]) {
      sh(script: 'ssh -o BatchMode=yes -o ServerAliveInterval=30 "$VPS" "cd $DEPLOY_DIR && docker compose ps --quiet $SERVICE"', returnStdout: true).trim()
    }
  }
  return !copies.isEmpty()
}
