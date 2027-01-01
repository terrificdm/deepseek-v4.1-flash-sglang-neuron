# The PD balancer (sglang_neuron.disaggregation.balancer, unmodified, from the serving image): 2 replicas on the two
# CPU nodes, behind a ClusterIP Service that the ALB Ingress targets by pod IP. Long streams: on a rollout or a node
# drain the pod first waits ${PRESTOP_SLEEP_S} s (preStop) so the ALB stops sending it new requests, then uvicorn
# stops accepting and lets running requests finish within terminationGracePeriodSeconds (${BALANCER_GRACE_S} s); the
# ALB's deregistration delay is the same length (40-ingress). Its /health answers 200 without touching the servers.
apiVersion: v1
kind: Service
metadata:
  name: dsv41-balancer
  namespace: ${NAMESPACE}
  labels: { app.kubernetes.io/name: dsv41-balancer, app.kubernetes.io/part-of: dsv41 }
spec:
  type: ClusterIP
  selector: { app.kubernetes.io/name: dsv41-balancer }
  ports:
    - { name: http, port: 8000, targetPort: 8000 }
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: dsv41-balancer
  namespace: ${NAMESPACE}
spec:
  minAvailable: 1
  selector:
    matchLabels: { app.kubernetes.io/name: dsv41-balancer }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: dsv41-balancer
  namespace: ${NAMESPACE}
  labels: { app.kubernetes.io/name: dsv41-balancer, app.kubernetes.io/part-of: dsv41 }
spec:
  replicas: 2
  strategy:
    type: RollingUpdate
    rollingUpdate: { maxUnavailable: 0, maxSurge: 1 }
  selector:
    matchLabels: { app.kubernetes.io/name: dsv41-balancer }
  template:
    metadata:
      labels: { app.kubernetes.io/name: dsv41-balancer, app.kubernetes.io/part-of: dsv41 }
    spec:
      automountServiceAccountToken: false
      enableServiceLinks: false
      nodeSelector: { dsv41.io/pool: cpu }
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: DoNotSchedule
          nodeTaintsPolicy: Honor          # a cordoned (draining) node does not count, so the replacement can start
          labelSelector: { matchLabels: { app.kubernetes.io/name: dsv41-balancer } }
      terminationGracePeriodSeconds: ${BALANCER_GRACE_S}
      securityContext:
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: balancer
          image: ${IMAGE_URI}
          command: ["/bin/bash", "/scripts/pd-start.sh", "serve", "balancer"]
          env:
            - name: POD_IP
              valueFrom: { fieldRef: { fieldPath: status.podIP } }
            - name: VISION
              valueFrom: { configMapKeyRef: { name: dsv41-pd-config, key: VISION } }
            - { name: PREFILL_URL, value: "http://dsv41-prefill.${NAMESPACE}.svc.cluster.local:${PREFILL_PORT}" }
            - { name: DECODE_URL, value: "http://dsv41-decode.${NAMESPACE}.svc.cluster.local:${DECODE_PORT}" }
            - { name: BOOTSTRAP_PORT, value: "${BOOTSTRAP_PORT}" }
            # the balancer's request trace in the pod log: one JSON line per request (the client's x-session-id or
            # x-correlation-id header, timings, status, prefill/decode picks; no prompt or answer text); "" = off
            - { name: BALANCER_TRACE_FILE, value: /dev/stdout }
          ports:
            - { name: http, containerPort: 8000 }
          resources:
            requests: { cpu: "1", memory: 2Gi }
            limits: { memory: 8Gi }
          securityContext:
            runAsUser: 0
            allowPrivilegeEscalation: false
            capabilities: { drop: ["ALL"] }
          lifecycle:
            preStop:
              sleep: { seconds: ${PRESTOP_SLEEP_S} }
          readinessProbe:
            httpGet: { path: /health, port: 8000 }
            periodSeconds: 5
            failureThreshold: 2
          livenessProbe:
            httpGet: { path: /health, port: 8000 }
            periodSeconds: 20
            timeoutSeconds: 5
            failureThreshold: 6
          volumeMounts:
            - { name: scripts, mountPath: /scripts, readOnly: true }
      volumes:
        - name: scripts
          configMap: { name: dsv41-pd-scripts, defaultMode: 0555 }
