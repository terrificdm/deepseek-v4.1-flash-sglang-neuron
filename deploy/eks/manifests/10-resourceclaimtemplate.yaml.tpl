# The devices of one PD server: all 16 Neuron devices of a trn2.48xlarge with Logical NeuronCore 2 (64 NeuronCores,
# TP 64), and all 16 EFA devices of the node (NIXL LIBFABRIC KV transfer). DRA only: no device plugin resources.
# Each pod gets its own claim from this template (EFA devices cannot be shared between pods).
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: trn2-pd-devices
  namespace: ${NAMESPACE}
spec:
  spec:
    devices:
      requests:
        - name: neurons
          exactly:
            deviceClassName: neuron.aws.com
            allocationMode: ExactCount
            count: 16
            selectors:
              - cel:
                  expression: "device.attributes['neuron.aws.com'].instanceType == 'trn2.48xlarge'"
        - name: efas
          exactly:
            deviceClassName: efa.networking.k8s.aws
            allocationMode: ExactCount
            count: 16
      config:
        - requests: ["neurons"]
          opaque:
            driver: neuron.aws.com
            parameters:
              apiVersion: neuron.aws.com/v1
              kind: NeuronConfig
              logicalNeuronCore: 2
