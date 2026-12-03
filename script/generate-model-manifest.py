#!/usr/bin/env python3
"""Build website/models.json: every model yapp can download, pinned to a Hugging Face revision,
with each file's size and SHA-256. Then sign it with the Sparkle key (script/sign-model-manifest.sh).

The app downloads a model's files from these exact URLs, checks every size and hash, and
refuses the manifest unless its signature matches the app's SUPublicEDKey.

Usage: python3 script/generate-model-manifest.py   (needs network; run on the publisher Mac)
"""
import hashlib, json, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HF = 'https://huggingface.co'

# Each model: id, and sources. A source is a pinned repo revision plus a rule mapping repo paths
# to the model folder's relative paths (None = skip). Bump a revision to publish a new version.
MODELS = [
    {
        'id': 'whisper-base.en',
        'sources': [
            ('argmaxinc/whisperkit-coreml', '0f63a7800b00dd0226abd051b906c246e1907482',
             lambda p: p.removeprefix('openai_whisper-base.en/') if p.startswith('openai_whisper-base.en/') else None),
            ('openai/whisper-base.en', '911407f4214e0e1d82085af863093ec0b66f9cd6',
             lambda p: p if p in ('tokenizer.json', 'tokenizer_config.json') else None),
        ],
    },
    {
        'id': 'parakeet-tdt-0.6b-v3',
        'sources': [
            ('FluidInference/parakeet-tdt-0.6b-v3-coreml', '7dd20fe6b1797d35f5e3307e8b1732d9a178edfe',
             lambda p: p if p.split('/')[0] in ('Preprocessor.mlmodelc', 'Encoder.mlmodelc', 'Decoder.mlmodelc',
                                                'JointDecisionv3.mlmodelc', 'parakeet_v3_vocab.json', 'config.json') else None),
        ],
    },
    {
        'id': 'nemotron-speech-streaming-en-560ms',
        'sources': [
            ('FluidInference/nemotron-speech-streaming-en-0.6b-coreml', '0651794847e50f9687bcaa096c3f8ec696ac6fc4',
             lambda p: (p.removeprefix('nemotron_coreml_560ms/')
                        if p.startswith('nemotron_coreml_560ms/') and '/encoder/' not in p
                        else p.replace('encoder-v2/560ms/', 'encoder/', 1)
                        if p.startswith('encoder-v2/560ms/') else None)),
        ],
    },
]


def tree(repo, rev):
    with urllib.request.urlopen(f'{HF}/api/models/{repo}/tree/{rev}?recursive=true') as r:
        return [x for x in json.load(r) if x['type'] == 'file']


def describe(repo, rev, entry, path):
    url = f'{HF}/{repo}/resolve/{rev}/{entry["path"]}'
    lfs = entry.get('lfs')
    if lfs:  # Large files: Hugging Face publishes their SHA-256 (the LFS object id).
        return {'path': path, 'url': url, 'size': lfs['size'], 'sha256': lfs['oid']}
    with urllib.request.urlopen(url) as r:  # Small files: download and hash.
        data = r.read()
    return {'path': path, 'url': url, 'size': len(data), 'sha256': hashlib.sha256(data).hexdigest()}


manifest = {'schema': 1, 'models': []}
for model in MODELS:
    files, version = [], []
    for repo, rev, rule in model['sources']:
        version.append(rev[:7])
        for entry in tree(repo, rev):
            path = rule(entry['path'])
            if path:
                files.append(describe(repo, rev, entry, path))
    files.sort(key=lambda f: f['path'])
    manifest['models'].append({'id': model['id'], 'version': '-'.join(version), 'files': files})
    print(f'{model["id"]}: {len(files)} files, {sum(f["size"] for f in files) / 1e6:.0f} MB')

out = ROOT / 'website' / 'models.json'
out.write_text(json.dumps(manifest, indent=1) + '\n')
print(f'Wrote {out}. Now sign it: ./script/sign-model-manifest.sh')
