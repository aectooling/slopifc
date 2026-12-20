#!/usr/bin/env python3
"""Dependency-free .NET affected-path routing for the .NET workflow."""
import os
import fnmatch
import sys
from ci_policy import full_validation

PATTERNS = ('src/slopifc/*', 'include/*', 'codegen/*', 'build.zig*', 'packages/dotnet/*',
            'testdata/*', 'scripts/build-dotnet-package', 'scripts/check-native-abi-symbols',
            'scripts/release-yak', 'scripts/make-diff-example', 'yak/*', 'examples/grasshopper/*',
            'scripts/check-release-version', 'scripts/setup-macos-x64-dotnet',
            'scripts/dotnet-routing.py', 'scripts/ci_policy.py',
            'LICENSE', 'THIRD_PARTY_NOTICES.md', '.github/workflows/dotnet.yml',
            # Resources the Grasshopper plugin embeds, so its compile check runs when they change.
            'shared/geometry-advice.json', 'examples/ifc-viewer/src/lib/pset-templates.generated.json')

def affected(paths):
    return any(fnmatch.fnmatchcase(p, pattern) for p in paths for pattern in PATTERNS)

def route(event, paths=(), tag=""):
    if event == 'release':
        return tag.startswith('v')
    if event == 'workflow_dispatch':
        return True
    if event in ('pull_request', 'push'):
        return affected(paths)
    raise ValueError('Unsupported event: ' + event)


if __name__ == '__main__':
    if '--route-event' in sys.argv:
        print('affected=' + str(route(os.environ['EVENT'], tag=os.environ.get('TAG', ''))).lower())
        print('full=' + str(full_validation(os.environ['EVENT'], os.environ.get('TAG', ''))).lower())
    elif '--route' in sys.argv:
        print('affected=' + str(affected(sys.stdin.buffer.read().decode().split('\0'))).lower())
        print('full=' + str(full_validation(os.environ['EVENT'])).lower())
    else:
        sys.exit('usage: dotnet-routing.py --route | --route-event')
