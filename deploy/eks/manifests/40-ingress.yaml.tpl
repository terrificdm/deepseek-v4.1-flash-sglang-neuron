# The public entry point: an internet-facing Application Load Balancer created by the AWS Load Balancer Controller.
#   inbound only from ${ALB_INBOUND_CIDRS}; HTTP :80 (no certificate in the validation; HTTPS: see the guide)
#   target-type ip: the balancer pods' VPC IPs (pod readiness gates: a new pod is Ready once the ALB sees it healthy)
#   least_outstanding_requests: a request goes to the balancer with the fewest requests in flight
#   idle timeout ${ALB_IDLE_TIMEOUT_S} s: below the balancer's uvicorn keep-alive (600 s, hard-coded), as AWS requires;
#     a non-streaming request that sends no byte for longer than this is cut, so long generations should stream
#   deregistration delay ${BALANCER_GRACE_S} s: a draining balancer keeps its running streams that long
#   subnets: one per AZ (an ALB needs two AZs); the balancers themselves run in the PD set's AZ
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: dsv41
  namespace: ${NAMESPACE}
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/ip-address-type: ipv4
    alb.ingress.kubernetes.io/subnets: ${ALB_SUBNETS}
    alb.ingress.kubernetes.io/inbound-cidrs: ${ALB_INBOUND_CIDRS}
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP": 80}]'
    alb.ingress.kubernetes.io/healthcheck-path: /health
    alb.ingress.kubernetes.io/healthcheck-port: traffic-port
    alb.ingress.kubernetes.io/healthcheck-interval-seconds: "10"
    alb.ingress.kubernetes.io/healthcheck-timeout-seconds: "5"
    alb.ingress.kubernetes.io/healthy-threshold-count: "2"
    alb.ingress.kubernetes.io/unhealthy-threshold-count: "2"
    alb.ingress.kubernetes.io/success-codes: "200"
    alb.ingress.kubernetes.io/load-balancer-attributes: idle_timeout.timeout_seconds=${ALB_IDLE_TIMEOUT_S},routing.http.drop_invalid_header_fields.enabled=true
    alb.ingress.kubernetes.io/target-group-attributes: load_balancing.algorithm.type=least_outstanding_requests,deregistration_delay.timeout_seconds=${BALANCER_GRACE_S}
    alb.ingress.kubernetes.io/tags: project=dsv41-eks
spec:
  ingressClassName: alb
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: dsv41-balancer
                port: { number: 8000 }
