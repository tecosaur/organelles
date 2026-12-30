"""A mail client that runs on `outside`: `client.py <function> <arguments as JSON>`."""

import email
import email.policy
import email.utils
import imaplib
import json
import re
import smtplib
import socket
import ssl
import sys
import time
import urllib.error
import urllib.request

import dkim
import dns.resolver
import spf

SENDER = "stranger@example.net"
trusted = ssl.create_default_context


def compose(sender, recipient, subject):
    return (f"From: {sender}\r\nTo: {recipient}\r\nSubject: {subject}\r\nMessage-ID: <{subject}@{sender.split('@')[1]}>\r\n"
            f"Date: {email.utils.formatdate()}\r\n\r\nThe body of {subject}.\r\n").encode()


def texts(name):
    return [b"".join(record.strings).decode() for record in dns.resolver.resolve(name, "TXT")]


def connect(recipient, address=None):
    """Connects to the server that receives mail for an address. For other domains, connects to the site's server, to test relaying."""
    domain = recipient.split("@")[1]
    context = trusted()
    try:
        host = str(min(dns.resolver.resolve(domain if domain.endswith("example.org") else "example.org", "MX")).exchange).rstrip(".")
    except dns.resolver.NoAnswer:
        # App names have address records, so the wildcard MX does not apply. The server uses a different name
        host, context.check_hostname = domain, False
    smtp = smtplib.SMTP(host, 25, local_hostname="smtp.example.net", timeout=30, source_address=(address or str(dns.resolver.resolve("example.net", "A")[0]), 0))
    smtp.starttls(context=context)
    return smtp


def policies():
    """The site's published policies for incoming mail: DMARC and MTA-STS."""
    assert texts("_mta-sts.example.org")[0].startswith("v=STSv1; id=")
    said = urllib.request.urlopen("https://mta-sts.example.org/.well-known/mta-sts.txt", timeout=10).read().decode()
    return {"dmarc": texts("_dmarc.example.org"), "connections": dict(line.split(": ", 1) for line in said.splitlines())}


def deliver(messages, sender=SENDER, address=None):
    """Sends messages to the site, and returns the response for each subject. Retries if deferred."""
    said, waiting, deadline = {}, dict(messages), time.time() + 30
    while waiting:
        subject, recipient = next(iter(waiting.items()))
        try:
            with connect(recipient, address) as smtp:
                said[subject] = attempt(smtp, sender, recipient, subject)
        except smtplib.SMTPServerDisconnected as error:
            said[subject] = f"4 {error}"
        if said[subject].startswith("4") and time.time() < deadline:
            time.sleep(0.5)
        else:
            del waiting[subject]
    return said


def attempt(smtp, sender, recipient, subject):
    try:
        smtp.sendmail(sender, [recipient], compose(sender, recipient, subject))
        return "accepted"
    except smtplib.SMTPRecipientsRefused as refused:
        code, reason = refused.recipients[recipient]
    except smtplib.SMTPResponseException as refused:
        code, reason = refused.smtp_code, refused.smtp_error
    return f"{code} {reason.decode()}"


def submit(user, password, messages, recipient=SENDER):
    """Submits messages as a user, and returns the response for each subject."""
    with smtplib.SMTP_SSL("mail.example.org", 465, context=trusted(), timeout=30) as smtp:
        smtp.login(user, password)
        return {subject: attempt(smtp, sender, recipient, subject) for subject, sender in messages.items()}


def imap(user, password):
    client = imaplib.IMAP4_SSL("mail.example.org", ssl_context=trusted(), timeout=30)
    client.login(user, password)
    return client


def make_folders(user, password, folders):
    client = imap(user, password)
    for folder in folders:
        status, said = client.create(folder)
        assert status == "OK", said


def folders_of(user, password, subjects, timeout=30):
    """The folder of each message by subject, once those given have arrived."""
    deadline = time.time() + timeout
    client = imap(user, password)
    while True:
        found = {}
        for line in client.list()[1]:
            folder = re.search(rb' "?([^"]+)"?$', line)[1].decode()
            client.select(f'"{folder}"', readonly=True)
            for message in client.fetch("1:*", "(BODY.PEEK[HEADER.FIELDS (SUBJECT)])")[1]:
                if isinstance(message, tuple):
                    found[message[1].decode().removeprefix("Subject:").strip()] = folder
        if set(subjects) <= found.keys() or time.time() > deadline:
            return found
        time.sleep(1)


def spam_result(user, password, subject):
    """The spam filter's findings for a delivered message."""
    client = imap(user, password)
    for folder in "INBOX", "Junk Mail":
        client.select(f'"{folder}"', readonly=True)
        for message in client.fetch("1:*", "(BODY.PEEK[HEADER])")[1]:
            if isinstance(message, tuple):
                headers = email.message_from_bytes(message[1], policy=email.policy.default)
                if headers["Subject"] == subject:
                    return {name: str(value) for name, value in headers.items() if name.lower().startswith("x-spam")}


def received(subject, timeout=30):
    """Verifies the latest message with a subject, once it arrives: its DKIM signature and SPF result."""
    deadline = time.time() + timeout
    while True:
        for message in reversed(json.load(urllib.request.urlopen("http://localhost:8000/messages"))):
            raw = message["message"].encode()
            parsed = email.message_from_bytes(raw, policy=email.policy.default)
            if parsed["Subject"] == subject:
                signature = dkim.DKIM(raw)
                return {
                    "from": parsed["From"].addresses[0].addr_spec, "envelope": message["from"], "to": message["to"], "port": message["port"],
                    "signed": signature.verify() and signature.domain.decode(),
                    "spf": spf.check2(i=message["client"], s=message["from"], h="mail.example.org")[0],
                }
        assert time.time() < deadline, f"{subject} did not arrive"
        time.sleep(0.5)


def get(url, authorization, body=None):
    headers = {"Authorization": authorization, "User-Agent": "Mozilla/5.0", "Depth": "0", "Content-Type": "application/json" if body and body[0] == "{" else "text/xml"}
    request = urllib.request.Request(url, body and body.encode(), headers, method="PROPFIND" if "/dav/" in url else None)
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            # event streams never end
            return response.status, "" if "event-stream" in response.headers["Content-Type"] else response.read().decode()
    except urllib.error.HTTPError as error:
        return error.code, ""
    except urllib.error.URLError as error:
        return str(error), ""


def greets(host, port):
    """Checks that a server responds with the expected protocol, over a trusted TLS connection."""
    with socket.create_connection((host, port), timeout=5) as plain:
        if port == 4190:
            # ManageSieve uses STARTTLS
            while not plain.recv(4096).rstrip().split(b"\r\n")[-1].startswith(b"OK"): pass
            plain.sendall(b"STARTTLS\r\n")
            plain.recv(4096)
        with trusted().wrap_socket(plain, server_hostname=host) as connection:
            return port == 443 or bool(connection.recv(1))


def advertised(address, authorization):
    """Requests every address found through autoconfiguration, and returns the status of each."""
    outlook = """<?xml version="1.0"?><Autodiscover xmlns="http://schemas.microsoft.com/exchange/autodiscover/outlook/requestschema/2006"><Request>
        <EMailAddress>%s</EMailAddress><AcceptableResponseSchema>http://schemas.microsoft.com/exchange/autodiscover/outlook/responseschema/2006a</AcceptableResponseSchema></Request></Autodiscover>""" % address
    sent = {"autodiscover.xml": outlook, "/jmap/": '{"using": ["urn:ietf:params:jmap:core"], "methodCalls": [["Core/echo", {}, "0"]]}'}
    follow = lambda url: get(url, authorization, next((body for end, body in sent.items() if url.endswith(end)), None))
    sources = [
        f"https://autoconfig.example.org/mail/config-v1.1.xml?emailaddress={address}",
        "https://autodiscover.example.org/autodiscover/autodiscover.xml",
        f"https://autodiscover.example.org/autodiscover/autodiscover.json?Email={address}&Protocol=AutodiscoverV1",
        "https://mail.example.org/.well-known/user-agent-configuration.json",
        "https://mail.example.org/.well-known/oauth-protected-resource",
        "https://example.org/.well-known/jmap",
    ]
    said = {source: follow(source) for source in sources}
    found = {source: status for source, (status, _) in said.items()}
    servers = {(str(record.target).rstrip("."), record.port) for name in ("_imaps._tcp", "_submissions._tcp", "_jmap._tcp")
               for record in dns.resolver.resolve(f"{name}.example.org", "SRV")}
    for _, document in said.values():
        servers |= {(host, int(port)) for host, port in re.findall(r"<(?:hostname|Server)>([^<]+)<.*?<[pP]ort>(\d+)<", document, re.DOTALL)}
        for url in set(re.findall(r"(https://[a-z.]*example\.org[^\s\"<>{]*)[\"<]", document)) - found.keys():
            found[url] = follow(url)[0]
    implied = {"imap": 993, "pop3": 995, "smtp": 465, "managesieve": 4190}
    protocols = json.loads(said["https://mail.example.org/.well-known/user-agent-configuration.json"][1])["protocols"]
    servers |= {(server["host"], implied[name]) for name, server in protocols.items() if "host" in server}
    for host, port in servers:
        try:
            found[f"{host}:{port}"] = greets(host, port)
        except OSError as error:
            found[f"{host}:{port}"] = str(error)
    return found


print(json.dumps(globals()[sys.argv[1]](**json.loads(sys.argv[2]))))
