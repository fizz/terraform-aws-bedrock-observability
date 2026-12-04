"""SSM Automation step: make sure one Bedrock Mantle project exists for an owner.

The Mantle endpoint's OpenAI-compatible projects API is the only way to create
a project in every partition, so the step signs its requests with SigV4 under
the automation role. It is idempotent: an active project with the owner's name
is reused, never duplicated. The project carries the owner tag that the
callers' policies match on. The project ID is written to SSM Parameter Store
in the same Region, where the mantle-attribution submodule reads it.
"""
import json
import urllib.error
import urllib.request

import boto3
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest


def _call(session, region_name, method_name, url, body=None):
    payload = json.dumps(body) if body is not None else None
    request = AWSRequest(method=method_name, url=url, data=payload,
                         headers={"Content-Type": "application/json"})
    SigV4Auth(session.get_credentials().get_frozen_credentials(), "bedrock-mantle", region_name).add_auth(request)
    http_request = urllib.request.Request(url, data=payload.encode() if payload else None,
                                          headers=dict(request.headers), method=method_name)
    try:
        with urllib.request.urlopen(http_request, timeout=30) as response:
            return json.loads(response.read().decode())
    except urllib.error.HTTPError as error:
        failure = f"{method_name} {url} returned {error.code}: {error.read().decode()[:500]}"
    # Raised outside the except block, unchained: SSM truncates the failure
    # message, and a chained urllib traceback hides the status code.
    raise RuntimeError(failure)


def _find_project(session, region_name, projects_url, project_name):
    after_id = None
    while True:
        page_url = projects_url + (f"?after={after_id}" if after_id else "")
        page = _call(session, region_name, "GET", page_url)
        for project in page.get("data", []):
            if project.get("name") == project_name and project.get("status") == "active":
                return project
        if not page.get("has_more"):
            return None
        after_id = page.get("last_id")


def handler(events, context):
    owner_name = events["Owner"]
    project_name = events["NamePrefix"] + owner_name
    parameter_name = events["ParameterPrefix"].rstrip("/") + "/" + owner_name
    session = boto3.Session()
    region_name = session.region_name
    projects_url = f"https://bedrock-mantle.{region_name}.{events['EndpointSuffix']}/v1/organization/projects"

    owner_tag_key = events["OwnerTagKey"]
    project = _find_project(session, region_name, projects_url, project_name)
    created = project is None
    if created:
        project = _call(session, region_name, "POST", projects_url,
                        {"name": project_name, "tags": {owner_tag_key: owner_name}})
    elif (project.get("tags") or {}).get(owner_tag_key) != owner_name:
        # A project made before the owner tag existed, or retagged by hand.
        # The callers' policies allow inference only where this tag names them.
        project = _call(session, region_name, "POST", f"{projects_url}/{project['id']}",
                        {"add_tags": {owner_tag_key: owner_name}})

    session.client("ssm").put_parameter(
        Name=parameter_name,
        Value=project["id"],
        Type="String",
        Overwrite=True,
        Description=f"Bedrock Mantle project for {owner_name}",
    )
    return {
        "ProjectId": project["id"],
        "ProjectArn": project.get("arn", ""),
        "Created": created,
        "Parameter": parameter_name,
    }
