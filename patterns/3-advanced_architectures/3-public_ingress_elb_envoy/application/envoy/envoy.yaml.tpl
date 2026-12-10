# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Proxy configuration with the TLS listeners, shared by both IaC tools: Terraform renders it with templatefile() and
# deploy.sh loads it; the CloudFormation Makefile renders it with envsubst, and the proxy stack loads it.
#
# The template only has plain placeholders (a name in braces after a dollar sign), so any tool can fill it in. A multi-line value (spiffe_bundle,
# amazon_root_cas, caller_identity_lua) is passed as a JSON string, and mqtt_principals as a JSON list of RBAC principals,
# one per allowed SPIFFE ID: JSON is valid YAML, so Envoy reads them as if they were written out here.
#
# Listener 443 (HTTPS): TLS with the ACM certificate. The client certificate is optional. A workload presents one with a
# SPIFFE ID and signs the request itself with IAM Roles Anywhere credentials for that certificate; the proxy forwards it
# unchanged. A user sends an Amazon Cognito access token in x-user-token and signs the request with Amazon Cognito identity
# pool credentials for the same user. The proxy never signs. RBAC requires a signature and exactly one of the two
# identities. The proxy resolves the Host header through the ingress VPC's private hosted zone (dynamic forward proxy), so
# any <name>.${domain_name} with a DNS record reaches its VPC Lattice service.
#
# Listener 8883 (MQTT over TLS): mutual TLS with a SPIFFE client certificate, then a new TLS connection to
# ${mqtt_domain_name}, which resolves to VPC Lattice (the resource configuration's custom domain name). The broker's Network
# Load Balancer terminates that connection with the ACM certificate.
static_resources:
  listeners:
  - name: https
    address:
      socket_address:
        address: 0.0.0.0
        port_value: 443
    filter_chains:
    - transport_socket:
        name: envoy.transport_sockets.tls
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
          require_client_certificate: false
          common_tls_context:
            alpn_protocols: ["h2", "http/1.1"]
            tls_certificate_sds_secret_configs:
            - name: "${certificate_arn}"
            # No match_typed_subject_alt_names here: with it, ELB for Envoy rejects a handshake without a client certificate,
            # which would lock users out. The rbac filter checks the SPIFFE ID instead.
            validation_context:
              trusted_ca:
                inline_string: ${spiffe_bundle}
      filters:
      - name: envoy.filters.network.http_connection_manager
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
          stat_prefix: https
          use_remote_address: true
          forward_client_cert_details: SANITIZE
          route_config:
            name: lattice_services
            virtual_hosts:
            - name: services
              domains: ["*.${domain_name}"]
              routes:
              # Every request arrives signed by its caller (SigV4): the proxy forwards it unchanged and never signs.
              - match:
                  prefix: "/"
                route:
                  cluster: lattice_services
                  timeout: 30s
          http_filters:
          # Users: validate the access token in x-user-token when there is one. A missing token passes on to RBAC; an invalid
          # one is rejected. The header stays on the request: the user signed it, so removing it would break the signature.
          - name: envoy.filters.http.jwt_authn
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.jwt_authn.v3.JwtAuthentication
              providers:
                cognito:
                  issuer: "${cognito_issuer}"
                  remote_jwks:
                    http_uri:
                      uri: "${cognito_issuer}/.well-known/jwks.json"
                      cluster: cognito_jwks
                      timeout: 5s
                    cache_duration: 600s
                    async_fetch: {}
                  # Only this header: not Authorization (it holds the signature) and not the access_token query parameter
                  from_headers:
                  - name: x-user-token
                  forward: true
                  payload_in_metadata: cognito
              rules:
              - match:
                  prefix: "/"
                requires:
                  requires_any:
                    requirements:
                    - provider_name: cognito
                    - allow_missing: {}
          # Every request must be signed, and come with exactly one identity the proxy can check: a workload certificate from
          # the trust domain, or an access token from the app client. VPC Lattice then checks that the signer is that identity.
          - name: envoy.filters.http.rbac
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBAC
              rules:
                action: ALLOW
                policies:
                  # A workload certificate, a request the workload signed with IAM Roles Anywhere credentials, and no user token
                  workloads:
                    permissions:
                    - and_rules:
                        rules:
                        - header:
                            name: authorization
                            string_match:
                              prefix: "AWS4-HMAC-SHA256 "
                        - not_rule:
                            header:
                              name: x-user-token
                              present_match: true
                    principals:
                    - authenticated:
                        principal_name:
                          prefix: "spiffe://${trust_domain}/"
                  # A valid access token, a request the user signed with Amazon Cognito identity pool credentials, and no client certificate
                  users:
                    permissions:
                    - header:
                        name: authorization
                        string_match:
                          prefix: "AWS4-HMAC-SHA256 "
                    principals:
                    - and_ids:
                        ids:
                        # authenticated: {} matches any TLS connection; a non-empty SAN or subject means a client certificate
                        - not_id:
                            authenticated:
                              principal_name:
                                safe_regex:
                                  regex: ".+"
                        - sourced_metadata:
                            metadata_matcher:
                              filter: envoy.filters.http.jwt_authn
                              path:
                              - key: cognito
                              - key: client_id
                              value:
                                string_match:
                                  exact: "${cognito_client_id}"
                        - sourced_metadata:
                            metadata_matcher:
                              filter: envoy.filters.http.jwt_authn
                              path:
                              - key: cognito
                              - key: token_use
                              value:
                                string_match:
                                  exact: access
          # Replace any client-sent x-caller-* headers with the authenticated identity.
          - name: envoy.filters.http.lua
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
              default_source_code:
                inline_string: ${caller_identity_lua}
          - name: envoy.filters.http.dynamic_forward_proxy
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.dynamic_forward_proxy.v3.FilterConfig
              dns_cache_config:
                name: lattice_services
                dns_lookup_family: V4_ONLY
                max_hosts: 256
          - name: envoy.filters.http.router
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router

  - name: mqtt
    address:
      socket_address:
        address: 0.0.0.0
        port_value: 8883
    filter_chains:
    - transport_socket:
        name: envoy.transport_sockets.tls
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
          require_client_certificate: true
          common_tls_context:
            tls_certificate_sds_secret_configs:
            - name: "${certificate_arn}"
            validation_context:
              trusted_ca:
                inline_string: ${spiffe_bundle}
              match_typed_subject_alt_names:
              - san_type: URI
                matcher:
                  prefix: "spiffe://${trust_domain}/"
      filters:
      - name: envoy.filters.network.rbac
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.filters.network.rbac.v3.RBAC
          stat_prefix: mqtt
          rules:
            action: ALLOW
            policies:
              mqtt_clients:
                permissions:
                - any: true
                principals: ${mqtt_principals}
      - name: envoy.filters.network.tcp_proxy
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy
          stat_prefix: mqtt
          cluster: mqtt_broker
          idle_timeout: 3600s

  clusters:
  # VPC Lattice services, resolved per request from the Host header. Upstream TLS checks the service certificate.
  - name: lattice_services
    lb_policy: CLUSTER_PROVIDED
    connect_timeout: 5s
    cluster_type:
      name: envoy.clusters.dynamic_forward_proxy
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.clusters.dynamic_forward_proxy.v3.ClusterConfig
        dns_cache_config:
          name: lattice_services
          dns_lookup_family: V4_ONLY
          max_hosts: 256
    typed_extension_protocol_options:
      envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
        "@type": type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
        upstream_http_protocol_options:
          auto_sni: true
          auto_san_validation: true
        explicit_http_config:
          http_protocol_options: {}
    transport_socket:
      name: envoy.transport_sockets.tls
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext
        common_tls_context:
          validation_context:
            trusted_ca:
              inline_string: ${amazon_root_cas}

  # Amazon Cognito JWKS endpoint (public).
  - name: cognito_jwks
    type: STRICT_DNS
    connect_timeout: 5s
    dns_lookup_family: V4_ONLY
    load_assignment:
      cluster_name: cognito_jwks
      endpoints:
      - lb_endpoints:
        - endpoint:
            address:
              socket_address:
                address: cognito-idp.${region}.amazonaws.com
                port_value: 443
    transport_socket:
      name: envoy.transport_sockets.tls
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext
        sni: cognito-idp.${region}.amazonaws.com
        common_tls_context:
          validation_context:
            trusted_ca:
              inline_string: ${amazon_root_cas}
            match_typed_subject_alt_names:
            - san_type: DNS
              matcher:
                exact: cognito-idp.${region}.amazonaws.com

  # MQTT broker by its custom domain name. In the ingress VPC it resolves to the VPC resource address (129.224.0.x).
  # Upstream TLS ends at the broker's Network Load Balancer, which presents the ACM certificate: it trusts the Amazon root CAs
  # and accepts only a certificate valid for that name (a wildcard SAN matches it).
  - name: mqtt_broker
    type: STRICT_DNS
    connect_timeout: 5s
    dns_lookup_family: V4_ONLY
    load_assignment:
      cluster_name: mqtt_broker
      endpoints:
      - lb_endpoints:
        - endpoint:
            address:
              socket_address:
                address: ${mqtt_domain_name}
                port_value: 8883
    transport_socket:
      name: envoy.transport_sockets.tls
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext
        sni: ${mqtt_domain_name}
        common_tls_context:
          validation_context:
            trusted_ca:
              inline_string: ${amazon_root_cas}
            match_typed_subject_alt_names:
            - san_type: DNS
              matcher:
                exact: ${mqtt_domain_name}
