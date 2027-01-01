# One PD server (rendered once for the prefill, once for the decode by scripts/05-deploy-workloads.sh).
# Placement: the trn2 node labelled dsv41.io/pd-role=${ROLE} (scripts/label-pd-node.sh), which keeps the role's
# node-local data (model, derived caches, compile caches under /mnt/k8s-disks/0/dsv41 on the RAID0 array) on the same
# node across restarts. Devices: the ResourceClaimTemplate trn2-pd-devices (16 Neuron + 16 EFA, DRA).
# Networking: pod network (VPC CNI), not hostNetwork: the EFA DRA driver refuses hostNetwork pods that claim EFA
# devices. The balancer reaches the pod through the headless Service below; decode pods reach the prefill's bootstrap
# server on ${BOOTSTRAP_PORT} at the same name; the KV cache moves over EFA (NIXL, LIBFABRIC backend).
# Start order: fetch-model (S3 -> node, sha256 checked) -> prepare (derived data) -> server (startupProbe allows
# ${STARTUP_MINUTES} min: a start on empty compile caches took 31-36 min, plus the prefill's weight cache on a new node).
apiVersion: v1
kind: Service
metadata:
  name: dsv41-${ROLE}
  namespace: ${NAMESPACE}
  labels: { app.kubernetes.io/name: dsv41-${ROLE}, app.kubernetes.io/part-of: dsv41 }
spec:
  clusterIP: None            # headless: the name resolves to the pod IP, so every port of the pod is reachable
  selector: { app.kubernetes.io/name: dsv41-${ROLE} }
  ports:
    - { name: http, port: ${PORT}, targetPort: ${PORT} }
    - { name: bootstrap, port: ${BOOTSTRAP_PORT}, targetPort: ${BOOTSTRAP_PORT} }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: dsv41-${ROLE}
  namespace: ${NAMESPACE}
  labels: { app.kubernetes.io/name: dsv41-${ROLE}, app.kubernetes.io/part-of: dsv41, dsv41.io/component: pd }
spec:
  replicas: 1
  strategy: { type: Recreate }   # the node's devices and data belong to one server at a time
  selector:
    matchLabels: { app.kubernetes.io/name: dsv41-${ROLE} }
  template:
    metadata:
      labels: { app.kubernetes.io/name: dsv41-${ROLE}, app.kubernetes.io/part-of: dsv41, dsv41.io/component: pd }
    spec:
      serviceAccountName: ${PD_SERVICE_ACCOUNT}   # Pod Identity: read-only on the model prefix (fetch-model)
      automountServiceAccountToken: false         # no Kubernetes API access needed
      enableServiceLinks: false
      nodeSelector:
        dsv41.io/pool: trn2
        dsv41.io/pd-role: ${ROLE}
      tolerations:
        - { key: aws.amazon.com/neuron, operator: Exists, effect: NoSchedule }
      affinity:
        podAntiAffinity:   # prefill and decode never share a node
          requiredDuringSchedulingIgnoredDuringExecution:
            - labelSelector: { matchLabels: { dsv41.io/component: pd } }
              topologyKey: kubernetes.io/hostname
      terminationGracePeriodSeconds: 120
      resourceClaims:
        - name: devices
          resourceClaimTemplateName: trn2-pd-devices
      securityContext:
        seccompProfile: { type: RuntimeDefault }
      initContainers:
        - name: fetch-model
          image: ${AWSCLI_IMAGE}
          command: ["/bin/bash", "/scripts/fetch-model.sh"]
          env:
            - { name: MODEL_S3_URI, value: "${MODEL_S3_URI}" }
            - { name: MODEL_NAME, value: "${MODEL_NAME}" }
            - { name: AWS_REGION, value: "${AWS_REGION}" }
          resources:
            requests: { cpu: "16", memory: 16Gi }
          securityContext:
            runAsUser: 0
            allowPrivilegeEscalation: false
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - { name: data, mountPath: /data, subPath: models }
            - { name: scripts, mountPath: /scripts, readOnly: true }
        - name: prepare
          image: ${IMAGE_URI}
          command: ["/bin/bash", "/scripts/pd-start.sh", "prepare", "${ROLE}"]
          env: &pdenv
            - name: POD_IP
              valueFrom: { fieldRef: { fieldPath: status.podIP } }
            - name: VISION
              valueFrom: { configMapKeyRef: { name: dsv41-pd-config, key: VISION } }
            - { name: SGLANG_WARMUP_TIMEOUT, value: "3600" }
          resources: &pdres
            claims: [{ name: devices }]
            requests: { cpu: "150", memory: 1000Gi, hugepages-2Mi: ${HUGEPAGES_2MI} }
            limits: { hugepages-2Mi: ${HUGEPAGES_2MI} }
          securityContext: &pdsec
            runAsUser: 0
            allowPrivilegeEscalation: false
            capabilities: { drop: ["ALL"], add: ["IPC_LOCK"] }   # IPC_LOCK: pinned (locked) memory for EFA / Neuron DMA
          volumeMounts: &pdmounts
${PD_MOUNTS}
      containers:
        - name: server
          image: ${IMAGE_URI}
          command: ["/bin/bash", "/scripts/pd-start.sh", "serve", "${ROLE}"]
          ports:
            - { name: http, containerPort: ${PORT} }
            - { name: bootstrap, containerPort: ${BOOTSTRAP_PORT} }
          env: *pdenv
          resources: *pdres
          securityContext: *pdsec
          volumeMounts: *pdmounts
          startupProbe:
            httpGet: { path: /health, port: ${PORT} }
            periodSeconds: 30
            timeoutSeconds: 10
            failureThreshold: ${STARTUP_PROBE_FAILURES}
          readinessProbe:
            httpGet: { path: /health, port: ${PORT} }
            periodSeconds: 15
            timeoutSeconds: 10
            failureThreshold: 4
          livenessProbe:     # process alive and listening; /health can be slow while a 1M-token prefill runs
            tcpSocket: { port: ${PORT} }
            periodSeconds: 30
            timeoutSeconds: 10
            failureThreshold: 10
      volumes:
        - name: data
          hostPath: { path: /mnt/k8s-disks/0/dsv41, type: Directory }   # created by the launch template user data on the RAID0 array
        - name: scripts
          configMap: { name: dsv41-pd-scripts, defaultMode: 0555 }
        - name: dshm
          emptyDir: { medium: Memory, sizeLimit: 256Gi }
