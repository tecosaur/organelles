"""Simulates the internet services that a site uses.

Provides the Cloudflare and Bunny APIs and serves DNS from the resulting zone. Web requests for every
host arrive through Caddy. Requests to localhost come from the test itself.
"""

import asyncio
import dataclasses
import http.client
import ipaddress
import itertools
import json
import os
import socket
import ssl
import struct
import subprocess
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, urlsplit

import dns.dnssec
import dns.message
import dns.name
import dns.rcode
import dns.rdata
import dns.rdataclass
import dns.rdatatype
import dns.rrset
from aiosmtpd.smtp import SMTP, AuthResult
from cryptography.hazmat.primitives.serialization import load_pem_private_key

ZONE = "example.org"
ELSEWHERE = {"A": "11.1.1.1", "AAAA": "2a12::1"}
# An address on Spamhaus's blocklist, for queries with the site's key
SPAMHAUS_LISTED = "2.2.2.11.tests-only-tests-only-tests-only-tests.zen.dq.spamhaus.net."
# Not resolvable, as their clients only trust built-in CAs
UNREACHABLE = {"raw.githubusercontent.com."}  # used by Librespeed




@dataclasses.dataclass
class Provider:
    name: str
    records: dict = dataclasses.field(default_factory=dict)

    def add(self, record, id):
        self.records[id] = record
        delegate_to(self)
        return record


def quoted(text):
    chunks = [text[i:i + 255] for i in range(0, len(text), 255)] or [""]
    return " ".join('"%s"' % chunk.replace("\\", "\\\\").replace('"', '\\"') for chunk in chunks)


def cloudflare_rdata(record):
    data = record.get("data") or {}
    match record["type"]:
        case "MX":
            return f'{record["priority"]} {record["content"]}'
        case "SRV":
            return "{priority} {weight} {port} {target}".format(**data)
        case "CAA":
            return '{flags} {tag} "{value}"'.format(**data)
        case "TXT" if not record["content"].startswith('"'):
            return quoted(record["content"])
    return record["content"]


BUNNY_TYPES = {0: "A", 1: "AAAA", 2: "CNAME", 3: "TXT", 4: "MX", 8: "SRV", 9: "CAA", 10: "PTR", 12: "NS"}


def bunny_rdata(record):
    field = lambda name: record.get(name, 0)
    match BUNNY_TYPES[record["Type"]]:
        case "MX":
            return f'{field("Priority")} {record["Value"]}'
        case "SRV":
            return f'{field("Priority")} {field("Weight")} {field("Port")} {record["Value"]}'
        case "CAA":
            return f'{field("Flags")} {record["Tag"]} "{record["Value"]}"'
        case "TXT":
            return quoted(record["Value"])
    return record["Value"]


def cloudflare_row(record):
    return record["name"].lower(), record["type"], max(record.get("ttl", 1), 60), cloudflare_rdata(record)


def bunny_row(record):
    name = f'{record["Name"]}.{ZONE}' if record["Name"] else ZONE
    return name.lower(), BUNNY_TYPES[record["Type"]], record["Ttl"], bunny_rdata(record)


cloudflare, bunny = Provider("cloudflare"), Provider("bunny")
rows_of = {"cloudflare": cloudflare_row, "bunny": bunny_row}
lock = threading.RLock()
ids = itertools.count(1)
# The provider that last received a record, as if the domain's nameservers had been moved to it
delegated = cloudflare


def delegate_to(provider):
    global delegated
    delegated = provider


def zone_rows(offered=False):
    """Records in the zone as (name, type, ttl, rdata) tuples. With offered, leaves out those marked offline."""
    with lock:
        return [rows_of[delegated.name](record) for record in delegated.records.values() if not offered or is_offered(record)]


# Bunny checks monitored records every 30 seconds, by ping or HTTP. Offline records are left out of DNS
# responses, unless all records for the name are offline.

OFFLINE = 2


def is_offered(record):
    group = lambda record: (record.get("Name"), record.get("Type"))
    return record.get("MonitorStatus") != OFFLINE or all(
        other.get("MonitorStatus") == OFFLINE for other in bunny.records.values() if group(other) == group(record))


def is_online(monitor, address):
    if monitor == 1:
        return subprocess.run(["ping", "-c", "4", "-i", "0.2", "-W", "2.5", address], stdout=subprocess.DEVNULL).returncode == 0
    try:
        web = http.client.HTTPConnection(address, 80, timeout=10)
        web.request("GET", "/")
        return web.getresponse().status < 500
    except (OSError, http.client.HTTPException):
        return False


def monitor_records():
    monitored = lambda: [record for record in bunny.records.values() if record.get("MonitorType")]
    check_of = lambda record: (record["MonitorType"], record["Value"])
    with ThreadPoolExecutor() as pool:
        while True:
            with lock:
                checks = list({check_of(record) for record in monitored()})
            online = dict(zip(checks, pool.map(lambda check: is_online(*check), checks)))
            with lock:
                for record in monitored():
                    if check_of(record) in online:
                        record["MonitorStatus"] = 1 if online[check_of(record)] else OFFLINE
            time.sleep(30)




def cloudflare_api(request):
    page = {"page": 1, "per_page": 100, "total_pages": 1}
    reply = lambda result, **info: (200, {"success": True, "errors": [], "messages": [], "result": result,
                                          "result_info": page | info})
    refuse = lambda status, why: (status, {"success": False, "errors": [{"code": status, "message": why}],
                                           "messages": [], "result": None})
    if not request.headers.get("Authorization", "").startswith("Bearer "):
        return refuse(403, "no token")

    def create(fields):
        id = f"record{next(ids)}"
        fields = {"content": "", "proxied": False} | fields | {"id": id, "zone_id": "zone1"}
        name = fields["name"].lower().rstrip(".")
        if name in ("", "@"):
            fields["name"] = ZONE
        elif name != ZONE and not name.endswith(f".{ZONE}"):
            fields["name"] = f"{name}.{ZONE}"
        return cloudflare.add(fields, id)

    match request.method, request.path.removeprefix("/client/v4").strip("/").split("/"):
        case "GET", ["zones"]:
            found = request.query.get("name", ZONE).rstrip(".") == ZONE
            return reply([{"id": "zone1", "name": ZONE, "status": "active"}] if found else [])
        case "GET", ["zones", "zone1", "dns_records"]:
            query = request.query
            found = [r for r in cloudflare.records.values()
                     if r["type"] == query.get("type", r["type"])
                     and r["name"].lower() == query.get("name", r["name"]).lower().rstrip(".")
                     and r["content"] == query.get("content.exact", r["content"])
                     and query.get("content.contains", "") in r["content"]]
            return reply(found, count=len(found), total_count=len(found))
        case "POST", ["zones", "zone1", "dns_records"]:
            return reply(create(request.json()))
        case "POST", ["zones", "zone1", "dns_records", "batch"]:
            batch = request.json()
            known = {r["id"] for r in batch.get("deletes", []) + batch.get("puts", [])}
            if not known <= cloudflare.records.keys():
                return refuse(404, "no such record")
            return reply({
                "deletes": [cloudflare.records.pop(r["id"]) for r in batch.get("deletes", [])],
                "puts": [cloudflare.add(cloudflare.records[r["id"]] | r, r["id"]) for r in batch.get("puts", [])],
                "posts": [create(r) for r in batch.get("posts", [])],
            })
        case method, ["zones", "zone1", "dns_records", id] if id in cloudflare.records:
            if method == "DELETE":
                return reply(cloudflare.records.pop(id))
            if method in ("PUT", "PATCH"):
                return reply(cloudflare.add(cloudflare.records[id] | request.json() | {"id": id}, id))
    return refuse(404, f"{request.method} {request.path} is not served here")


def bunny_api(request):
    if not request.headers.get("AccessKey"):
        return 401, {"Message": "no key"}
    zone = {"Id": 1, "Domain": ZONE, "DnsSecEnabled": False, "Records": list(bunny.records.values())}
    match request.method, request.path.strip("/").split("/"):
        case "GET", ["dnszone"]:
            found = [zone] if request.query.get("search", "") in ZONE else []
            return 200, {"Items": found, "CurrentPage": 1, "TotalItems": len(found), "HasMoreItems": False}
        case "GET", ["dnszone", "1"]:
            return 200, zone
        case "PUT", ["dnszone", "1", "records"]:
            id = next(ids)
            return 201, bunny.add(request.json() | {"Id": id}, id)
        case method, ["dnszone", "1", "records", id] if int(id) in bunny.records:
            if method == "DELETE":
                del bunny.records[int(id)]
                return 204, None
            if method == "POST":
                bunny.add(bunny.records[int(id)] | request.json() | {"Id": int(id)}, int(id))
                return 204, None
        case "GET", ["region"]:
            return 200, [{"RegionCode": code, "Latitude": lat, "Longitude": lon, "AllowLatencyRouting": True}
                         for code, lat, lon in [("DE", 50.1, 8.7), ("SG", 1.35, 103.8), ("NY", 40.7, -74.0)]]
    return 404, {"Message": f"{request.method} {request.path} is not served here"}


# DNS: authoritative for the zone, recursive for everything else

ROOT = dns.name.root
root_key = load_pem_private_key(open(os.environ["DNS_ROOT_KEY"], "rb").read(), None)
root_dnskey = dns.dnssec.make_dnskey(root_key.public_key(), "ECDSAP256SHA256", flags=257)


def rrset(name, ttl, type, *rdatas):
    return dns.rrset.from_rdata(name, ttl, *(
        dns.rdata.from_text(dns.rdataclass.IN, type, text, origin=ROOT, relativize=False) for text in rdatas))


def signed(rrset):
    # Backdated, as the machines' clocks may differ
    signature = dns.dnssec.sign(rrset, root_key, ROOT, root_dnskey, inception=time.time() - 86400, lifetime=30 * 86400)
    return [rrset, dns.rrset.from_rdata(rrset.name, rrset.ttl, signature)]


def soa(name):
    # The same values as Bunny
    return rrset(name, 900, "SOA", "ns1.nameserver.example.net. admin.example.net. 1 7200 900 1209600 86400")


def root_answer(name, type):
    """Answer and authority from the root zone, signed as the machines validate DNSSEC.

    Shows every top-level domain as unsigned, so that nothing below needs signing.
    """
    if name == ROOT and type == "DNSKEY":
        return signed(dns.rrset.from_rdata(ROOT, 3600, root_dnskey)), []
    if name == ROOT and type == "SOA":
        return signed(soa(ROOT)), []
    types = "NS SOA RRSIG NSEC DNSKEY" if name == ROOT else "NS RRSIG NSEC"
    return [], signed(soa(ROOT)) + signed(rrset(name, 60, "NSEC", f"\\000.{name.to_text().lstrip('.')} {types}"))


def zone_answer(name, type):
    """Answer, authority and status for a name in the site's zone."""
    apex = dns.name.from_text(ZONE)
    held = {}
    for owner, kind, ttl, rdata in zone_rows(offered=True):
        held.setdefault(dns.name.from_text(owner), {}).setdefault(kind, (ttl, []))[1].append(rdata)
    held.setdefault(apex, {}).update(SOA=None, NS=(60, ["ns1.nameserver.example.net."]))

    def at(name):
        if name in held:
            return held[name]
        if any(owner.is_subdomain(name) for owner in held):
            return {}
        # A wildcard only applies below the closest existing name
        while name != apex:
            name = name.parent()
            if (wildcard := dns.name.Name(("*",)) + name) in held:
                return held[wildcard]
            if name in held:
                break
        return None

    answer = []
    while True:
        kinds = at(name)
        if kinds is None:
            return answer, [soa(apex)], dns.rcode.NXDOMAIN
        if type == "SOA" and "SOA" in kinds:
            return answer + [soa(apex)], [], dns.rcode.NOERROR
        if type in kinds:
            ttl, rdatas = kinds[type]
            return answer + [rrset(name, ttl, type, *rdatas)], [], dns.rcode.NOERROR
        if "CNAME" not in kinds or len(answer) > 8:
            return answer, [soa(apex)], dns.rcode.NOERROR
        ttl, [target] = kinds["CNAME"]
        answer.append(rrset(name, ttl, "CNAME", target))
        name = dns.name.from_text(target)
        if not name.is_subdomain(apex):
            return answer + elsewhere(name, type)[0], [], dns.rcode.NOERROR


def elsewhere(name, type):
    if name.to_text() == SPAMHAUS_LISTED and type == "A":
        return [rrset(name, 60, "A", "127.0.0.2")], []
    if name.labels[0].isdigit():
        # Any other DNS blocklist lookup, never listed
        return [], [soa(dns.name.Name(name.labels[-3:]))]
    if type in ELSEWHERE and name.to_text().lower() not in UNREACHABLE:
        return [rrset(name, 60, type, ELSEWHERE[type])], []
    if type == "TXT" and len(name) == 3:
        # Mail from other domains is also sent from this machine
        return [rrset(name, 60, "TXT", '"v=spf1 a -all"')], []
    return [], [soa(dns.name.Name(name.labels[-3:]))]


def resolve(wire, limit=65535):
    query = dns.message.from_wire(wire)
    reply = dns.message.make_response(query, recursion_available=True)
    [question] = query.question
    name, type = question.name.canonicalize(), dns.rdatatype.to_text(question.rdtype)
    if name.is_subdomain(dns.name.from_text(ZONE)):
        reply.answer, reply.authority, status = zone_answer(name, type)
        reply.set_rcode(status)
    elif name == ROOT or (len(name) == 2 and type in ("DS", "DNSKEY")):
        reply.answer, reply.authority = root_answer(name, type)
    else:
        reply.answer, reply.authority = elsewhere(name, type)
    return reply.to_wire(max_size=limit, prefer_truncation=True)


def serve_dns_datagrams():
    server = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_RECVPKTINFO, 1)
    server.bind(("::", 53))
    while True:
        wire, extra, _, client = server.recvmsg(65535, 256)
        try:
            limit = max(512, dns.message.from_wire(wire).payload)
            # Reply from the address that was queried, and let routing choose the interface
            info = [(level, kind, data[:16] + struct.pack("@I", 0)) for level, kind, data in extra]
            server.sendmsg([resolve(wire, min(limit, 1232))], info, 0, client)
        except Exception as error:
            print(f"a DNS datagram from {client[0]} went unanswered: {error!r}", flush=True)


async def serve_dns_stream(reader, writer):
    try:
        while True:
            [length] = struct.unpack("!H", await reader.readexactly(2))
            reply = resolve(await reader.readexactly(length))
            writer.write(struct.pack("!H", len(reply)) + reply)
            await writer.drain()
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        writer.close()


# Mail: an authenticated relay, and the servers of all other domains

messages = []


class Mailbox:
    def __init__(self, port):
        self.port = port

    async def handle_DATA(self, server, session, envelope):
        messages.append({"port": self.port, "login": session.auth_data, "client": session.peer[0], "from": envelope.mail_from,
                         "to": envelope.rcpt_tos, "message": envelope.content.decode(errors="replace")})
        return "250 kept"


def mail_server(port, **options):
    return lambda: SMTP(Mailbox(port), hostname="smtp.example.net", enable_SMTPUTF8=True, **options)


# Web services

alerts, unexpected = [], []
failure = None
recovered = threading.Event()


def provider(api):
    def answer(request):
        if failure:
            # The client has already given up by the time the provider recovers
            if failure == "timeout":
                recovered.wait()
            return 503, {"message": "the test has made this fail"}
        with lock:
            return api(request)
    return answer


def ntfy(request):
    if request.path == "/v1/health":
        return 200, {"healthy": True}
    try:
        alert = json.loads(request.body)
        alert["topic"]
    except (ValueError, TypeError, KeyError):
        alert = {"topic": request.path.strip("/"), "message": request.body.decode(errors="replace")}
        alert |= {name: request.headers[name] for name in ("Title", "Priority", "Tags") if request.headers.get(name)}
    alerts.append(alert)
    return 200, {"id": str(len(alerts)), "time": int(time.time()), "event": "message"} | alert


def github(request):
    if request.path == "/stalwartlabs/spam-filter/releases/latest/download/spam-filter-rules.json.gz":
        return 200, open(os.environ["SPAM_FILTER_RULES"], "rb").read()
    return unknown_host(request)


def own_address(request):
    return 200, str(ipaddress.ip_address(request.headers["X-Forwarded-For"].split(",")[0].strip()))


def control(request):
    global failure
    match request.method, request.path.strip("/").split("/"):
        case "GET", ["tls"]:
            return 200, "any name may have a certificate"
        case "GET", ["records"]:
            return 200, zone_rows()
        case "GET", ["records", "offered"]:
            return 200, zone_rows(offered=True)
        case "GET", ["alerts"]:
            return 200, alerts
        case "GET", ["messages"]:
            return 200, messages
        case "GET", ["unexpected"]:
            return 200, unexpected
        case "POST", ["provider", ("error" | "timeout") as mode]:
            failure = mode
            recovered.clear()
            return 200, "failing"
        case "POST", ["provider", "well"]:
            failure = None
            recovered.set()
            return 200, "well"
    return 404, "no such control"


# Headscale does not start without a list of relays
RELAYS = {"Regions": {"1": {"RegionID": 1, "RegionCode": "test", "RegionName": "Test", "Nodes": [
    {"Name": "1", "RegionID": 1, "HostName": "derp1.tailscale.com", "IPv4": ELSEWHERE["A"], "IPv6": ELSEWHERE["AAAA"]}]}}}


def tailscale(request):
    return (200, RELAYS) if request.path == "/derpmap/default" else unknown_host(request)


HOSTS = {
    "localhost": control,
    "api.cloudflare.com": provider(cloudflare_api),
    "api.bunny.net": provider(bunny_api),
    "ntfy.sh": ntfy,
    "controlplane.tailscale.com": tailscale,
    "github.com": github,
    "icanhazip.com": own_address,
    "api64.ipify.org": own_address,
    # The metadata is signed, so it cannot be faked. A 503 would be retried.
    "mds.fidoalliance.org": lambda request: (403, "refused"),
}


def unknown_host(request):
    entry = {"host": request.host, "method": request.method, "path": request.path}
    if entry not in unexpected:
        unexpected.append(entry)
    return 404, "nothing is here"


class Request(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # Headers and body are written separately, which would cause a delay
    disable_nagle_algorithm = True

    def serve(self):
        self.method, url = self.command, urlsplit(self.path)
        self.path, self.query = url.path, dict(parse_qsl(url.query, keep_blank_values=True))
        self.host = self.headers.get("Host", "").split(":")[0].lower()
        self.body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        try:
            status, content = HOSTS.get(self.host, unknown_host)(self)
        except Exception as error:
            print(f"{self.method} {self.host}{self.path} failed here: {error!r}", flush=True)
            status, content = 500, {"message": repr(error)}
        if isinstance(content, bytes):
            kind, body = "application/octet-stream", content
        elif isinstance(content, str):
            kind, body = "text/plain", content.encode()
        else:
            kind, body = "application/json", b"" if content is None else json.dumps(content).encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        if status != 204:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.method != "HEAD":
            self.wfile.write(body)

    def handle(self):
        try:
            super().handle()
        except ConnectionError:
            pass

    do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = do_OPTIONS = serve

    def json(self):
        return json.loads(self.body)


async def main():
    tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    tls.load_cert_chain(os.environ["TLS_CERTIFICATE"], os.environ["TLS_KEY"])
    relay = {"auth_required": True, "authenticator": lambda *_: AuthResult(success=True)}
    loop = asyncio.get_running_loop()
    await loop.create_server(mail_server(25), port=25)
    await loop.create_server(mail_server(465, auth_require_tls=False, **relay), port=465, ssl=tls)
    await loop.create_server(mail_server(587, tls_context=tls, require_starttls=True, **relay), port=587)
    await asyncio.start_server(serve_dns_stream, port=53)
    await asyncio.start_server(serve_dns_stream, port=853, ssl=tls)
    threading.Thread(target=serve_dns_datagrams, daemon=True).start()
    threading.Thread(target=monitor_records, daemon=True).start()
    web = ThreadingHTTPServer(("127.0.0.1", 8000), Request)
    threading.Thread(target=web.serve_forever, daemon=True).start()
    socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM).sendto(b"READY=1", os.environ["NOTIFY_SOCKET"])
    await asyncio.Event().wait()


asyncio.run(main())
