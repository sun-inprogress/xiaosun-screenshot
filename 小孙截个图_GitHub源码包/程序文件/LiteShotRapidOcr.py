import os
import base64
import contextlib
import re
import sys
from pathlib import Path
from statistics import median


def combine_lines(result):
    if result.txts is None or result.boxes is None:
        return ""

    rows = []
    for box, text in zip(result.boxes, result.txts):
        text = text.strip()
        if not text:
            continue
        xs = [float(point[0]) for point in box]
        ys = [float(point[1]) for point in box]
        left, right, top, bottom = min(xs), max(xs), min(ys), max(ys)
        height = max(1.0, bottom - top)
        center = (top + bottom) / 2
        matching = [row for row in rows if abs(row['center'] - center) <= min(row['height'], height) * 0.45]
        if matching:
            row = min(matching, key=lambda item: abs(item['center'] - center))
            row['items'].append((left, right, text))
        else:
            rows.append({'center': center, 'height': height, 'items': [(left, right, text)]})

    lines = []
    for row in sorted(rows, key=lambda item: item['center']):
        current = ''
        previous_right = None
        current_left = None
        for left, right, text in sorted(row['items']):
            if previous_right is None:
                current = text
                current_left = left
            else:
                gap = left - previous_right
                if gap > row['height'] * 2:
                    lines.append({'text': current, 'left': current_left, 'right': previous_right,
                                  'center': row['center'], 'height': row['height']})
                    current = text
                    current_left = left
                    previous_right = None
                else:
                    if gap < 0 and current and text and current[-1] == text[0]:
                        text = text[1:]
                    separator = ' ' if gap > row['height'] * 0.45 else ''
                    current += separator + text
            previous_right = max(right, previous_right or right)
        if current:
            lines.append({'text': current, 'left': current_left, 'right': previous_right,
                          'center': row['center'], 'height': row['height']})
    return combine_paragraphs(lines)


def combine_paragraphs(lines):
    if not lines:
        return ''

    gaps = []
    for previous, current in zip(lines, lines[1:]):
        height = max(previous['height'], current['height'])
        gap = current['center'] - previous['center'] - (previous['height'] + current['height']) / 2
        if 0 <= gap <= height:
            gaps.append(gap)
    typical_gap = median(gaps) if gaps else 0
    list_marker = re.compile(r'^\s*(?:[•●▪◦\-*]|\d{1,3}[.、)）]|[一二三四五六七八九十]+[、.])\s*')
    paragraphs = []
    paragraph = lines[0]['text']
    previous = lines[0]
    for current in lines[1:]:
        height = max(previous['height'], current['height'])
        vertical_gap = current['center'] - previous['center'] - (previous['height'] + current['height']) / 2
        horizontal_overlap = min(previous['right'], current['right']) - max(previous['left'], current['left'])
        indent = current['left'] - previous['left']
        begins_list = bool(list_marker.match(current['text']))
        previous_is_list = bool(list_marker.match(previous['text']))
        sentence_end = bool(re.search(r'[。！？.!?][”’"\'）)]*$', previous['text']))
        prev_width = max(1, previous['right'] - previous['left'])
        current_width = max(1, current['right'] - current['left'])
        short_end = prev_width < current_width * 0.72
        numeric_field_end = (bool(re.search(r'\d\s*$', previous['text']))
                             and bool(re.match(r'^[\u4e00-\u9fff]', current['text']))
                             and vertical_gap > height * 0.4)
        separate = (
            vertical_gap < -height * 0.4
            or vertical_gap > max(height * 0.9, typical_gap * 1.8 + height * 0.25)
            or horizontal_overlap <= 0
            or abs(indent) > height * 3
            or begins_list
            or (previous_is_list and indent < -height * 0.6)
            or (sentence_end and (short_end or indent > height * 0.8))
            or numeric_field_end
        )
        if separate:
            paragraphs.append(paragraph)
            paragraph = current['text']
        else:
            previous_char = paragraph[-1:]
            next_char = current['text'][:1]
            needs_space = previous_char.isascii() and next_char.isascii() and previous_char.isalnum() and next_char.isalnum()
            paragraph += (' ' if needs_space else '') + current['text']
        previous = current
    paragraphs.append(paragraph)
    return '\n'.join(paragraphs)


def create_engine():
    package_path = Path(os.environ.get('LITESHOT_OCR_ENGINE', Path(__file__).resolve().parent / 'LiteShotOcrEngine'))
    model_path = package_path / 'rapidocr' / 'models'
    for name in ('PP-OCRv6_det_small.onnx', 'ch_ppocr_mobile_v2.0_cls_mobile.onnx', 'PP-OCRv6_rec_small.onnx'):
        if not (model_path / name).is_file():
            raise RuntimeError('The local OCR model is unavailable')
    sys.path.insert(0, str(package_path))
    from rapidocr import RapidOCR

    return RapidOCR()


def recognize(engine, image_path, output_path):
    result = engine(image_path)
    text = combine_lines(result)
    if not text:
        raise RuntimeError('No text recognized')
    Path(output_path).write_text(text, encoding='utf-8-sig')


def main():
    if len(sys.argv) == 2 and sys.argv[1] == '--worker':
        with contextlib.redirect_stdout(sys.stderr):
            engine = create_engine()
        for line in sys.stdin:
            try:
                encoded_image, encoded_output = line.rstrip('\r\n').split('\t', 1)
                image_path = base64.b64decode(encoded_image, validate=True).decode('utf-8')
                output_path = base64.b64decode(encoded_output, validate=True).decode('utf-8')
                with contextlib.redirect_stdout(sys.stderr):
                    recognize(engine, image_path, output_path)
                print('OK', flush=True)
            except Exception:
                print('ERROR', flush=True)
        return
    image_path, output_path = sys.argv[1:3]
    recognize(create_engine(), image_path, output_path)


if __name__ == '__main__':
    main()
