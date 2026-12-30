#!/usr/bin/env python3

from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse
import re
import socketserver
import sys
import threading
import binascii
import json

apiOrg = 'sentry-sdks'
apiProject = 'sentry-dart-plugin'
uri = urlparse(sys.argv[1] if len(sys.argv) > 1 else 'http://127.0.0.1:8000')
uploads = {}
# (HTTP method, release) of each request that names a release.
releaseRequests: list[tuple[str, str]] = []


def registerUpload(name: str):
    if name not in uploads:
        uploads[name] = \
            {'count': 1}
    else:
        uploads[name]['count'] += 1


class Handler(BaseHTTPRequestHandler):
    body = None

    def do_GET(self) -> None:
        self.start_response()

        if self.path == "/STOP":
            print("HTTP server stopping!")
            self.writeResponse(HTTPStatus.OK, "text/plain", '')
            threading.Thread(target=self.server.shutdown).start()
            return

        if self.isApi('/api/0/organizations/{}/chunk-upload/'.format(apiOrg)):
            self.writeJSON('{"url":"' + uri.geturl() + self.path + '",'
                           '"chunkSize":8388608,"chunksPerRequest":64,"maxFileSize":2147483648,'
                           '"maxRequestSize":33554432,"concurrency":1,"hashAlgorithm":"sha1","compression":["gzip"],'
                           '"accept":["debug_files","release_files","pdbs","sources","bcsymbolmaps", "artifact_bundles", "artifact_bundles_v2"]}')
        elif self.isApi('/api/0/organizations/{}/repos/'.format(apiOrg)):
            self.writeJSONFile("integration-server-assets/repos.json")
        elif self.isApi('/api/0/organizations/{}/releases/{{release}}/previous-with-commits/'.format(apiOrg)):
            self.writeJSON('{ }')
        elif self.isApi('/api/0/projects/{}/{}/releases/{{release}}/files/'.format(apiOrg, apiProject)):
            self.writeJSONFile("integration-server-assets/artifacts.json")
        else:
            self.writeNoApiMatchesError()

        self.flushLogs()

    def do_POST(self) -> None:
        self.start_response()

        if self.headers.get('Authorization') != 'Bearer env-fixture-token':
            self.writeResponse(HTTPStatus.UNAUTHORIZED, 'text/plain', 'Unexpected token')
            return

        if self.isApi('api/0/projects/{}/{}/files/difs/assemble/'.format(apiOrg, apiProject)):
            # Request body example:
            # {
            #   "9a01653a...":{"name":"UnityPlayer.dylib","debug_id":"eb4a7644-...","chunks":["f84d3907945cdf41b33da8245747f4d05e6ffcb4", ...]},
            #   "4185e454...":{"name":"UnityPlayer.dylib","debug_id":"86d95b40-...","chunks":[...]}
            # }
            # Response body to let the CLI know we have the symbols already (we don't need to test the actual upload):
            # {
            #   "9a01653a...":{"state":"ok","missingChunks":[]},
            #   "4185e454...":{"state":"ok","missingChunks":[]}
            # }
            jsonRequest = json.loads(self.body)
            jsonResponse = '{'
            for key, value in jsonRequest.items():
                jsonResponse += '"{}"'.format(key)
                jsonResponse += ':{"state":"ok","missingChunks":[]},'
                registerUpload(value['name'])
            jsonResponse = jsonResponse.rstrip(',') + '}'
            self.writeJSON(jsonResponse)
        elif self.isApi('api/0/projects/{}/{}/releases/'.format(apiOrg, apiProject)):
            self.writeJSONFile("integration-server-assets/release.json")
        # sentry-cli 3.x creates releases via the organization endpoint.
        elif self.isApi('api/0/organizations/{}/releases/'.format(apiOrg)):
            release = json.loads(self.body)
            if release.get('projects') != [apiProject]:
                self.writeResponse(HTTPStatus.BAD_REQUEST, 'text/plain', 'Unexpected release project')
                return
            releaseRequests.append((self.command, release['version']))
            self.writeJSONFile("integration-server-assets/release.json")
        elif self.isApi('/api/0/organizations/{}/releases/{{release}}/deploys/'.format(apiOrg)):
            self.writeJSONFile("integration-server-assets/deploy.json")
        elif self.isApi('/api/0/projects/{}/{}/releases/{{release}}/files/'.format(apiOrg, apiProject)):
            self.writeJSONFile("integration-server-assets/artifact.json")
        elif self.isApi('/api/0/organizations/{}/releases/{{release}}/assemble/'.format(apiOrg)):
            self.writeJSONFile("integration-server-assets/assemble-artifacts-response.json")
        elif self.isApi('/api/0/projects/{}/{}/files/dsyms/'.format(apiOrg, apiProject)):
            self.writeJSONFile("integration-server-assets/debug-info-files.json")
        elif self.isApi('/api/0/projects/{}/{}/files/dsyms/associate/'.format(apiOrg, apiProject)):
            self.writeJSONFile("integration-server-assets/associate-dsyms-response.json")
        elif self.isApi('/api/0/projects/{}/{}/reprocessing/'.format(apiOrg, apiProject)):
            self.writeJSON('{ }')
        elif self.isApi('api/0/organizations/{}/chunk-upload/'.format(apiOrg)):
            self.writeJSON('{ }')
        elif self.isApi('/api/0/organizations/{}/artifactbundle/assemble/'.format(apiOrg)):
            if json.loads(self.body).get('projects') != [apiProject]:
                self.writeResponse(HTTPStatus.BAD_REQUEST, 'text/plain', 'Unexpected upload project')
                return
            self.writeJSON('{"state":"created","missingChunks":[]}')
        else:
            self.writeNoApiMatchesError()

        self.flushLogs()

    def do_PUT(self) -> None:
        self.start_response()

        if self.isApi('/api/0/organizations/{}/releases/{{release}}/'.format(apiOrg)):
            self.writeJSONFile("integration-server-assets/release.json")
        elif self.isApi('/api/0/projects/{}/{}/releases/{{release}}/'.format(apiOrg, apiProject)):
            self.writeJSONFile("integration-server-assets/release.json")
        else:
            self.writeNoApiMatchesError()

        self.flushLogs()

    def start_response(self):
        self.body = None
        self.log_request()

    def log_request(self, size=None):
        body = self.body = self.requestBody()
        if body:
            body = self.body[0:min(1000, len(body))]
        self.log_message('"%s" %s%s',
                         self.requestline, "({} bytes)".format(size) if size else '', body)

    # Note: this may only be called once during a single request - can't `.read()` the same stream again.
    def requestBody(self):
        if self.command == "POST" and 'Content-Length' in self.headers:
            length = int(self.headers['Content-Length'])
            content = self.rfile.read(length)
            try:
                return content.decode("utf-8")
            except:
                return binascii.hexlify(bytearray(content))
        return None

    # A `{release}` segment in `api` matches any release and records it.
    def isApi(self, api: str) -> bool:
        noQueryAPI = api.split('?')[0].strip('/')
        noQueryPath = self.path.split('?')[0].strip('/')
        pattern = re.escape(noQueryAPI).replace(
            re.escape('{release}'), '(?P<release>[^/]+)')
        match = re.fullmatch(pattern, noQueryPath)
        if match is None:
            return False
        self.log_message("Matched API endpoint {}".format(api))
        release = match.groupdict().get('release')
        if release is not None:
            releaseRequests.append((self.command, unquote(release)))
        return True

    def writeNoApiMatchesError(self):
        err = "Error: no API matched {} '{}'".format(self.command, self.path)
        self.log_error(err.replace('%', '%%'))
        self.writeResponse(HTTPStatus.NOT_IMPLEMENTED,
                           "text/plain", err)

    def writeJSONFile(self, file_name: str):
        json_file = open(file_name, "r")
        self.writeJSON(json_file.read())
        json_file.close()

    def writeJSON(self, string: str):
        self.writeResponse(HTTPStatus.OK, "application/json", string)

    def writeResponse(self, code: HTTPStatus, type: str, body: str):
        self.send_response_only(code)
        self.send_header("Content-type", type)
        self.send_header("Content-Length", len(body))
        self.end_headers()
        self.wfile.write(str.encode(body))

    def flushLogs(self):
        sys.stdout.flush()
        sys.stderr.flush()


class Server(ThreadingHTTPServer):
    # HTTPServer.server_bind() resolves the bound address through
    # socket.getfqdn(), a reverse DNS lookup that can stall for tens of seconds
    # on CI runners and delay the readiness signal the tests wait for.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


try:
    httpd = Server((uri.hostname, uri.port), Handler)
    print("INTEGRATION_SERVER_READY", flush=True)
    print("HTTP server listening on {}".format(uri.geturl()), flush=True)
    print("To stop the server, execute a GET request to {}/STOP".format(uri.geturl()), flush=True)
    target = httpd.serve_forever()
except KeyboardInterrupt:
    pass
finally:
    print('Release requests:')
    for method, release in releaseRequests:
        print('  {} {}'.format(method, release))
    print('Upload stats:')
    for k in sorted(uploads):
        v = uploads[k]
        print('  {}: count={}'.format(k, v['count']))
