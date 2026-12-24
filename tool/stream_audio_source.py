"""解析工作区选用的插件源码；独立构建的原生探针可显式指定工作树。"""
import json
import os
from pathlib import Path
from urllib.parse import urljoin, urlparse
from urllib.request import url2pathname


def stream_audio_root():
    explicit = os.environ.get('STREAM_AUDIO_ROOT')
    if explicit:
        return Path(explicit).resolve(strict=True)
    config = Path(__file__).resolve().parents[1] / '.dart_tool/package_config.json'
    if config.is_file():
        for package in json.loads(config.read_text(encoding='utf-8'))['packages']:
            if package['name'] == 'stream_audio':
                uri = urlparse(urljoin(config.as_uri(), package['rootUri']))
                return Path(url2pathname(uri.path)).resolve(strict=True).parents[1]
    raise RuntimeError('Run flutter pub get or set STREAM_AUDIO_ROOT')


if __name__ == '__main__':
    print(stream_audio_root())
