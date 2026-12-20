"""Render the offline usage calculator from the replayed synthetic archive trials."""
import json
from pathlib import Path
from statistics import median

from eval_archive import fixtures

TEMPLATE = Path(__file__).with_suffix('.html')
METHODS = ('default', 'focus', 'hybrid', 'dense', 'packed', 'fusion', 'selective')
SCOPED = ('default', 'hybrid', 'scoped_hybrid', 'packed', 'compact', 'scoped_packed')


def method_stats(label, runs, questions):
    values = [run['summary'][label] for run in runs]
    if not all(v['n'] == len(questions) and not v['execution_failed'] and not v['truncated']
               and not v['not_dispatched'] for v in values):
        raise ValueError('missing responses in budget comparison')
    snippets = []
    for run in runs:
        selected = [r for r in run['rows'] if r['variant'] == label]
        items = {r['id']: [r['output'], r['evidence'], r['status']] for r in selected}
        if len(selected) != len(items) or items.keys() != questions.keys():
            raise ValueError('missing or repeated budget question')
        snippets.append(items)

    def tokens(field):
        return median(v[field]['tokens'] for v in values)

    return dict(evidence=[v['supported'] for v in values],
                passes=[v['strict'] for v in values],
                positive=values[0]['positive'], eligible=values[0]['negative'],
                abstained=[v['abstained'] for v in values],
                input=tokens('input'), output=tokens('output'), embed=tokens('embedding'),
                p95=round(median(v['lookup_ms']['p95'] for v in values), 2),
                snippets=snippets)


def comparison(reports):
    """reports maps fixed, relative filenames to checked analyzer results."""
    data = {}
    for kind, group, scope, methods in [('all', 'shared-v2', '', METHODS),
                                        ('scope', 'scope-new-v1', 'new', SCOPED)]:
        cases, notes = fixtures(scope)
        questions = {c['id']: [c['query'], c['fact'], c.get('theme', '')] for c in cases}
        info = data[kind] = dict(questions=questions)
        for hardware, reps in [('gpu', 3), ('cpu', 1)]:
            paths = [f'data/index/{hardware}-{group}/run-{i}.json' for i in range(1, reps+1)]
            runs = [reports[name] for name in paths]
            first = runs[0]['index']
            build = first['embedding']['tokens']
            for run in runs:
                index = run['index']
                if (run.get('scope', '') != scope or set(run['summary']) != set(methods)
                        or run.get('separate') or run.get('only') or not run['answers']
                        or run['model'] != 'qwen3-vl:2b-instruct'
                        or run['embedding'] != 'qwen3-embedding:0.6b'
                        or index['records'] != len(notes) or index['embedding']['tokens'] != build
                        or index['float_bytes'] != first['float_bytes']
                        or index['packed_bytes'] != first['packed_bytes']):
                    raise ValueError('unexpected conditions in budget comparison')
            stats = {method: method_stats(method, runs, questions) for method in methods}
            info[hardware] = dict(
                questions=len(questions), files=paths, reps=reps, build=build,
                buildTime=round(median(r['index']['build_ms'] for r in runs)/1000, 2),
                rawLength=first['float_bytes'], packedLength=first['packed_bytes'], methods=stats,
            )
    return data


def render(data):
    source = TEMPLATE.read_text(encoding='utf-8')
    if source.count('@@data@@') != 1:
        raise ValueError('invalid budget template')
    payload = json.dumps(data, ensure_ascii=False, separators=(',', ':'), allow_nan=False)
    # Never let generated text end the script tag. The renderer uses textContent.
    payload = payload.replace('<', r'\u003c').replace('>', r'\u003e').replace('&', r'\u0026')
    return source.replace('@@data@@', payload).encode('utf-8')
