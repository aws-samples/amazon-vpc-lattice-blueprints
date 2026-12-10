-- Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
-- SPDX-License-Identifier: MIT-0
--
-- Sets the caller identity headers that VPC Lattice auth policies and the services read.
-- Runs after jwt_authn and RBAC, so the request is signed and the caller is authenticated with exactly one of:
--   - an Amazon Cognito access token in x-user-token (users), validated by jwt_authn
--   - a client certificate with a SPIFFE ID in its URI SAN (workloads), already checked against the trust bundle in the TLS
--     handshake (peerCertificatePresented is used because peerCertificateValidated is false on resumed sessions)
-- The x-caller-id and x-caller-type headers that the client sent are removed first. The headers are not part of the
-- caller's signature, so the proxy can add them to a signed request. The auth policies require x-caller-id to match a
-- principal tag of the signer's session: the SPIFFE ID of the certificate behind IAM Roles Anywhere credentials, or the
-- sub of the user behind Amazon Cognito identity pool credentials. The proxy can label a request, but cannot make it
-- pass as someone else.

function envoy_on_request(handle)
  local headers = handle:headers()
  headers:remove("x-caller-id")
  headers:remove("x-caller-type")

  local caller_id = nil
  local caller_type = nil

  local jwt = handle:streamInfo():dynamicMetadata():get("envoy.filters.http.jwt_authn")
  if jwt ~= nil and jwt["cognito"] ~= nil and jwt["cognito"]["sub"] ~= nil then
    caller_id = jwt["cognito"]["sub"]
    caller_type = "user"
  else
    -- An SVID has exactly one URI SAN
    local ssl = handle:streamInfo():downstreamSslConnection()
    if ssl ~= nil and ssl:peerCertificatePresented() then
      local uri_sans = ssl:uriSanPeerCertificate()
      if uri_sans ~= nil and #uri_sans == 1 then
        caller_id = uri_sans[1]
        caller_type = "workload"
      end
    end
  end

  if caller_id ~= nil then
    headers:add("x-caller-id", caller_id)
    headers:add("x-caller-type", caller_type)
  end
end
