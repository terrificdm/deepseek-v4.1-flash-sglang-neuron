# The AgentX point as a Kubernetes Job (agentx_job.sh renders and runs it). The client needs more memory than a
# small client machine has (its dataset process grew past 17 GB at 30% of the 393 traces), so it runs on a trn2 node,
# next to the PD pod there: it tolerates the trn2 taint, claims no Neuron or EFA device and asks for a bounded share
# of CPU and memory. It runs agentx_c16.sh (from a ConfigMap) in the serving image, which already holds this
# repository's config/versions.env and scripts/summarize_agentx.py, against the in-cluster balancer Service (not the
# ALB). The tokenizer is the model directory on the node (read-only). Results stay in the pod for HOLD_S seconds after
# the run so agentx_job.sh can copy them out.
apiVersion: batch/v1
kind: Job
metadata:
  name: ${AGENTX_JOB}
  namespace: ${NAMESPACE}
  labels: { app.kubernetes.io/name: dsv41-agentx, app.kubernetes.io/part-of: dsv41 }
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 10800
  template:
    metadata:
      labels: { app.kubernetes.io/name: dsv41-agentx, app.kubernetes.io/part-of: dsv41 }
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      nodeSelector: { dsv41.io/pool: trn2, dsv41.io/pd-role: "${AGENTX_NODE_ROLE}" }
      tolerations:
        - { key: aws.amazon.com/neuron, operator: Exists, effect: NoSchedule }
      securityContext:
        seccompProfile: { type: RuntimeDefault }
      containers:
        - name: agentx
          image: ${IMAGE_URI}
          command: ["/bin/bash", "-c"]
          args:
            - |
              bash /opt/dsv41-tutorial/deploy/eks/validate/agentx_c16.sh /work/agentx /work/out "$DURATION_S" "$CONCURRENCY"
              rc=$?; echo "AGENTX_JOB_EXIT $rc"; touch /work/out/.finished
              sleep "$HOLD_S"; exit $rc
          env:
            - { name: ALB_URL, value: "http://dsv41-balancer.${NAMESPACE}.svc.cluster.local:8000" }
            - { name: MODEL_META, value: /model }
            - { name: PF_METRICS, value: "http://dsv41-prefill.${NAMESPACE}.svc.cluster.local:30000/metrics" }
            - { name: DEC_METRICS, value: "http://dsv41-decode.${NAMESPACE}.svc.cluster.local:30001/metrics" }
            - { name: DURATION_S, value: "${AGENTX_DURATION_S}" }
            - { name: CONCURRENCY, value: "${AGENTX_CONCURRENCY}" }
            - { name: HOLD_S, value: "${AGENTX_HOLD_S}" }
            - { name: HOME, value: /work/home }
            - { name: HF_HOME, value: /work/hf }
          resources:
            requests: { cpu: "16", memory: 128Gi, ephemeral-storage: 100Gi }
            limits: { cpu: "32", memory: 192Gi, ephemeral-storage: 200Gi }
          securityContext:
            runAsUser: 0
            allowPrivilegeEscalation: false
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - { name: work, mountPath: /work }
            - { name: shm, mountPath: /dev/shm }
            - { name: data, mountPath: /model, subPath: "models/${MODEL_NAME}", readOnly: true }
            - { name: script, mountPath: /opt/dsv41-tutorial/deploy/eks/validate, readOnly: true }
      volumes:
        - { name: work, emptyDir: { sizeLimit: 200Gi } }
        - { name: shm, emptyDir: { medium: Memory, sizeLimit: 16Gi } }
        - { name: data, hostPath: { path: /mnt/k8s-disks/0/dsv41, type: Directory } }   # the PD data dir (20-pd-server)
        - { name: script, configMap: { name: dsv41-agentx-script, defaultMode: 0555 } }
