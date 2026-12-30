import secrets
import shlex
from urllib.parse import parse_qs, urlencode, urlsplit

WEBMAIL = "https://mail.example.org"


def ask(function, **arguments):
    """Runs a function from client.py on `outside`."""
    # on SIGINT, it reports what it was waiting for
    return json.loads(outside.succeed(f"timeout -s INT 90 {mail_client} {function} {shlex.quote(json.dumps(arguments))}"))


def open_webmail(name):
    """Signs in to Bulwark through Authelia. Returns the access token, or the error response."""
    status, address, page = visit(f"{WEBMAIL}/en/login", name)
    assert status == 200 and "bulwark" in page.lower(), (status, address)
    verifier, callback = secrets.token_urlsafe(48), f"{WEBMAIL}/en/auth/callback"
    query = urlencode({
        "client_id": "bulwark", "response_type": "code", "redirect_uri": callback, "state": secrets.token_urlsafe(16),
        "scope": "openid profile mail_account offline_access", "code_challenge_method": "S256",
        "code_challenge": base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("="),
    })
    _, address, _ = visit(f"https://auth.example.org/api/oidc/authorization?{query}", name)
    asked = parse_qs(urlsplit(address).query)
    if "flow_id" in asked:
        consent = {"flow_id": asked["flow_id"][0], "client_id": "bulwark", "consent": True, "pre_configure": False}
        onward = post_as(name, "https://auth.example.org/api/oidc/consent", consent)["data"]["redirect_uri"]
        _, address, _ = visit(onward, name)
    answer = parse_qs(urlsplit(address).query)
    if "code" not in answer:
        return answer
    token = post_as(name, f"{WEBMAIL}/api/auth/token?slot=0", {"code": answer["code"][0], "code_verifier": verifier, "redirect_uri": callback, "slot": 0})
    # Bulwark reads mail immediately, which also creates the accounts of group members
    inbox(token["access_token"])
    return token["access_token"]


def jmap(token, method, using="mail", **arguments):
    said = json.loads(_post(f"{WEBMAIL}/jmap/", {"using": ["urn:ietf:params:jmap:core", f"urn:{using}"], "methodCalls": [[method, arguments, "0"]]},
                            f"-H 'Authorization: Bearer {token}'"))
    [name, result, _] = said["methodResponses"][0]
    assert name != "error" and not result.get("notCreated"), result
    return result


def inbox(token):
    """The subjects of someone's mail, read through JMAP as Bulwark does."""
    account = json.loads(outside.succeed(f"curl -sSf -H 'Authorization: Bearer {token}' {WEBMAIL}/jmap/session"))["primaryAccounts"]["urn:ietf:params:jmap:mail"]
    ids = jmap(token, "Email/query", "ietf:params:jmap:mail", accountId=account)["ids"]
    return {mail["subject"] for mail in jmap(token, "Email/get", "ietf:params:jmap:mail", accountId=account, ids=ids, properties=["subject"])["list"]}


def comes_and_goes(step):
    """Checks that Ada can receive mail, and that mail she sends is valid."""
    [said] = ask("deliver", messages={f"to Ada, {step}": "ada@example.org"}).values()
    assert said == "accepted", said
    found = ask("folders_of", **ada, subjects=[f"to Ada, {step}"])
    assert found.get(f"to Ada, {step}") == "INBOX", found
    [said] = ask("submit", **ada, messages={f"from Ada, {step}": "ada@example.org"}).values()
    assert said == "accepted", said
    found = ask("received", subject=f"from Ada, {step}")
    assert found["from"] == "ada@example.org" and found["signed"] == "example.org", found
    return found


deploy("plain")

with subtest("the first user can receive and send mail"):
    add_person("ada", "admin", "storyteller")
    sign_in_twice("ada")
    found = ask("received", subject="Confirm your identity")
    assert found["from"] == found["envelope"] == "noreply@auth.example.org" and found["signed"] == "example.org", found
    secret = jmap(open_webmail("ada"), "x:AppPassword/set", "stalwart:jmap", create={"mail": {"description": "Mail"}})["created"]["mail"]["secret"]
    ada = {"user": "ada@example.org", "password": secret}
    found = comes_and_goes("at first")
    assert found["spf"] == "pass" and found["port"] == 25, found
    said = ask("policies")
    assert said["dmarc"] == ["v=DMARC1; p=reject"], said
    assert said["connections"].items() >= {"mode": "enforce", "mx": "mail.example.org"}.items(), said

deploy("addressed")

with subtest("group members get mail after signing in, and others do not"):
    add_person("carol", "friends")
    add_person("dave")
    assert ask("deliver", messages={"too soon": "carol@friends.example.org"})["too soon"].startswith("550")
    sign_in_twice("carol")
    carol = open_webmail("carol")
    sign_in("dave")
    assert open_webmail("dave")["error"] == ["access_denied"]

with subtest("mail is delivered to the right user and folder"):
    ask("make_folders", **ada, folders=["work", "work/invoices"])
    said = ask("deliver", messages={
        "hers": "ada@example.org",
        "caught": "anything@example.org",
        "caught beneath": "anything@shop.example.org",
        "tagged": "ada+work@example.org",
        "filed": "work.invoices@ada.example.org",
        "filed as near as can be": "work.receipts@ada.example.org",
        "filed nowhere": "unknown@ada.example.org",
        "Ben's": "ben@example.org",
        "Carol's": "carol@friends.example.org",
        "passed on": "someone@example.com",
        "an app's": "noreply@books.example.org",
    })
    refused = {subject: said.pop(subject) for subject in ("passed on", "an app's")}
    assert set(said.values()) == {"accepted"}, said
    assert all(reason.startswith("550") for reason in refused.values()), refused
    assert "write to admin@example.org" in refused["an app's"], refused
    folders = {"hers": "INBOX", "caught": "INBOX", "caught beneath": "INBOX", "tagged": "work", "filed": "work/invoices",
               "filed as near as can be": "work", "filed nowhere": "INBOX", "to Ada, at first": "INBOX"}
    found = ask("folders_of", **ada, subjects=list(folders))
    assert found == folders, found
    assert inbox(carol) == {"Carol's"}, inbox(carol)

with subtest("Spamhaus is asked with the site's key"):
    said = ask("deliver", messages={"from a listed server": "ada@example.org"}, address="11.2.2.2")
    ask("folders_of", **ada, subjects=["from a listed server"])
    listed, other = [ask("spam_result", **ada, subject=subject) for subject in ("from a listed server", "hers")]
    assert "RBL_SPAMHAUS_SBL" in str(listed) and "SPAMHAUS" not in str(other), (said, listed, other)

with subtest("users and apps cannot send as others"):
    said = ask("deliver", messages={"forged": "ada@example.org"}, sender="ben@example.org")
    found = ask("folders_of", **ada, subjects=["forged"])
    assert found.get("forged") == "Junk Mail", (said, found)
    said = ask("submit", **ada, messages={
        "as herself": "ada@example.org", "as she files": "work@ada.example.org", "as she catches": "anything@example.org",
        "as Ben": "ben@example.org", "as Carol": "carol@friends.example.org", "as another domain": "ada@example.net",
    })
    assert [answer[:3] for answer in said.values()] == ["acc", "acc", "acc", "501", "501", "501"], said
    alpha.succeed("printf 'From: ada@example.org\\r\\nTo: stranger@example.net\\r\\nSubject: from an app\\r\\n\\r\\nHello\\r\\n' > /tmp/message")
    for envelope in "ada@example.org", "noreply@books.example.org":
        _, said = alpha.execute("systemd-run -q --wait --pipe --slice=confine-storyteller.slice $(command -v curl) -sSv smtp://127.0.0.1:10587 "
                                f"--mail-from {envelope} --mail-rcpt stranger@example.net -T - < /tmp/message 2>&1")
        assert "< 550 5.7.1" in said, said

with subtest("an app can send mail"):
    books = "https://books.example.org/api/v2"
    csrf = json.loads(visit(f"{books}/auth/csrf", "ada")[2])["csrfToken"]
    status, address, _ = visit(f"{books}/auth/signin/authelia", "ada", f"--data-urlencode csrfToken={csrf} --data-urlencode callbackUrl=https://books.example.org/")
    assert (status, address) == (200, "https://books.example.org/"), (status, address)
    post_as("ada", f"{books}/invites", {"email": "guest@example.net", "bookRead": True})
    found = ask("received", subject='Invited to the "Books @ example.org" Storyteller library')
    assert found["to"] == ["guest@example.net"] and found["from"] == found["envelope"] == "noreply@books.example.org" and found["signed"] == "example.org", found

with subtest("every advertised mail service responds"):
    found = ask("advertised", address="ada@example.org", authorization="Basic " + base64.b64encode(f"{ada['user']}:{ada['password']}".encode()).decode())
    assert not (wrong := {address: answer for address, answer in found.items() if answer not in (True, 200, 207)}), wrong
    told = {"mail.example.org:993", "mail.example.org:465", "mail.example.org:4190", *(f"{WEBMAIL}/{path}" for path in ("jmap/", "dav/cal", "dav/card"))}
    assert told <= found.keys(), told - found.keys()
    for path in ("admin/", "account/"):
        assert visit(f"{WEBMAIL}/{path}")[0] == 200, path

with subtest("signing out of webmail revokes its tokens"):
    open_webmail("ada")
    post_as("ada", f"{WEBMAIL}/api/auth/token?slot=0&end_session=true", {}, "DELETE")
    said = alpha.succeed("journalctl -b -u authelia-main -o cat --grep 'Revocation Request'")
    assert "successfully processed" in said and '"level":"error"' not in said, said

reboot()

with subtest("mail still works after a reboot"):
    comes_and_goes("after a reboot")
    sign_in_twice("carol")
    assert inbox(open_webmail("carol")) == {"Carol's"}

deploy("relayed")

with subtest("mail is sent through a relay"):
    assert comes_and_goes("by a relay")["port"] == 587
