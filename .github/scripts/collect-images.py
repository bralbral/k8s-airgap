#!/usr/bin/env python3
"""Extract image fields from rendered YAML, with Docker Hub normalization."""
import sys
from pathlib import Path
import yaml


class ManifestLoader(yaml.SafeLoader):
    pass


# PyYAML's legacy YAML 1.1 resolver treats bare '=' (used in CRD enum
# lists) as a special value tag instead of the YAML 1.2 string it is.
ManifestLoader.add_constructor('tag:yaml.org,2002:value', ManifestLoader.construct_scalar)


def normalize(image):
    image = image.strip()
    first = image.split('/')[0]
    if '/' not in image:
        image = 'docker.io/library/' + image
    elif '.' not in first and ':' not in first and first != 'localhost':
        image = 'docker.io/' + image
    if image.startswith('docker.io/') and image.count('/') == 1:
        image = image.replace('docker.io/', 'docker.io/library/', 1)
    if '@sha256:' not in image and ':' not in image.rsplit('/', 1)[-1]:
        raise ValueError(f'Unpinned image: {image}')
    if image.endswith(':latest'):
        raise ValueError(f'Unpinned image: {image}')
    return image


def walk(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == 'image' and isinstance(value, str):
                yield normalize(value)
            elif key == 'args' and isinstance(value, list):
                # The Operator injects this image into the agent it creates at runtime.
                for arg in value:
                    if isinstance(arg, str) and arg.startswith('--prometheus-config-reloader='):
                        yield normalize(arg.split('=', 1)[1])
            else:
                yield from walk(value)
    elif isinstance(node, list):
        for value in node:
            yield from walk(value)


def compose_images(directory, include_lab=True):
    """Images CI can fetch; pull_policy=never means a separately supplied archive."""
    for path in Path(directory).glob('*/compose.yaml'):
        for service in yaml.safe_load(path.read_text())['services'].values():
            if not include_lab and (path.parent.name != 'monitoring' or service.get('profiles')):
                continue
            if service.get('pull_policy') == 'never':
                continue
            yield normalize(service['image'])


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] in ('--compose-dir', '--thanos-compose-dir'):
        images = compose_images(sys.argv[2], include_lab=sys.argv[1] == '--compose-dir')
    elif len(sys.argv) == 1:
        images = (image for doc in yaml.load_all(sys.stdin, Loader=ManifestLoader) for image in walk(doc))
    else:
        raise SystemExit('Usage: collect-images.py [--compose-dir DIRECTORY | --thanos-compose-dir DIRECTORY]')
    for image in sorted(set(images)):
        print(image)
