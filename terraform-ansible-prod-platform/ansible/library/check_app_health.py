#!/usr/bin/python
import json
import urllib.request
from ansible.module_utils.basic import AnsibleModule


def main():
    module = AnsibleModule(
        argument_spec=dict(
            url=dict(type="str", required=True),
            expected_status=dict(type="int", default=200),
        ),
        supports_check_mode=True,
    )

    url = module.params["url"]
    expected = module.params["expected_status"]

    if module.check_mode:
        module.exit_json(changed=False, status=expected, msg="Check mode skipped HTTP call")

    try:
        with urllib.request.urlopen(url, timeout=5) as response:
            status_code = response.getcode()
            body = json.loads(response.read().decode())
            if status_code == expected and body.get("status") == "healthy":
                module.exit_json(changed=False, status=status_code, response=body)
            else:
                module.fail_json(msg=f"Unexpected health payload: {body}", status=status_code)
    except Exception as e:
        module.fail_json(msg=f"Health check failed for {url}: {str(e)}", status=0)


if __name__ == "__main__":
    main()
