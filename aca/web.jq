# Body of one container app (web-blue or web-green) for the Azure REST API.
# scripts/platform-aca.sh runs it with jq.
#   $s        release settings of the region (from Key Vault)
#   $color    blue or green
#   $image    full image name
#   $release  changes with every pipeline run, so every run starts new replicas
{
  location: $s.location,
  identity: {
    type: "UserAssigned",
    userAssignedIdentities: { ($s.aca.identity_id): {} }
  },
  properties: {
    environmentId: $s.aca.environment_id,
    workloadProfileName: "Consumption",
    configuration: {
      # One active revision. Blue and green are two apps, and the gateway
      # chooses between them.
      activeRevisionsMode: "Single",
      ingress: { external: true, targetPort: $s.port, transport: "auto", allowInsecure: false },
      registries: [{ server: $s.registry, identity: $s.aca.identity_id }],
      # Container Apps reads the values from Key Vault. They are not here.
      secrets: [
        { name: "db-password", keyVaultUrl: "\($s.vault_uri)secrets/db-password", identity: $s.aca.identity_id },
        { name: "redis-key", keyVaultUrl: "\($s.vault_uri)secrets/redis-key", identity: $s.aca.identity_id }
      ]
    },
    template: {
      terminationGracePeriodSeconds: 60,
      containers: [{
        name: "web",
        image: $image,
        resources: { cpu: $s.cpu, memory: "\($s.memory_gib)Gi" },
        env: (
          ($s.env | to_entries | map({ name: .key, value: .value })) + [
            { name: "COLOR", value: $color },
            { name: "REDIS_KEY_PREFIX", value: "\($color):" },
            { name: "RELEASE", value: $release },
            { name: "DB_PASSWORD", secretRef: "db-password" },
            { name: "REDIS_PASSWORD", secretRef: "redis-key" }
          ]
        ),
        probes: [
          { type: "Startup", httpGet: { path: "/health", port: $s.port }, periodSeconds: 3, failureThreshold: 20 },
          { type: "Readiness", httpGet: { path: "/health", port: $s.port }, periodSeconds: 10, timeoutSeconds: 5 },
          { type: "Liveness", httpGet: { path: "/health", port: $s.port }, periodSeconds: 15, timeoutSeconds: 5 }
        ]
      }],
      scale: {
        minReplicas: $s.min_replicas,
        maxReplicas: $s.max_replicas,
        rules: [{
          name: "cpu",
          custom: { type: "cpu", metadata: { type: "Utilization", value: ($s.cpu_target | tostring) } }
        }]
      }
    }
  }
}
