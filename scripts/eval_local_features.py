"""Run a real local model through the production authenticated Go request handlers."""
import argparse
import base64
from collections import Counter
import http.client
import json
import math
from pathlib import Path
import re
import secrets
import statistics
import time

from evalkit.calibration import grade, rate
from evalkit.chart_audit import audit_chart, compare_chart_rules
from evalkit.runtime import go_test, hash_file, local_server, source_revision
from local_model_fixture import local_bridge

VISION = ('I02', 'I01', 'V01', 'V02')
MEMORY = Path(__file__).resolve().parents[1] / 'backend/internal/gateway/testdata/local-memory.json'
HOLDOUT = MEMORY.with_name('local-holdout.json')
CONFIRMATION = MEMORY.with_name('local-confirmation.json')
ARCHIVE = frozenset(f'日常记录：晚间散步第{i}段。' for i in range(1, 769))
SETS = {
    'development': (MEMORY, 'TestLocalFeatureMemory', 16, 'H',
                    '98a36fc8e3051e777e128bd44d5b70482aec31f4d1eb5cc6053d468f3fc4157e'),
    'holdout': (HOLDOUT, 'TestLocalFeatureHoldout', 24, 'T',
                '0e891ce08f546657b29bbbd52916311bca7f76dd2db5b5c8495f97054e84db14'),
    'confirmation': (CONFIRMATION, 'TestLocalFeatureConfirmation', 24, 'U',
                     'bf674e4585424c36bfd6b76208747dd45a4b2d868a99860a942de62adec50c6a'),
    'growth': (MEMORY.with_name('local-growth.json'), 'TestLocalFeatureGrowth', 24, 'A',
               '5294cd5d6230bef6b634a6bcf2c26fa62d5e68b7e7089f1bb96be6d5e8b911f6'),
}


def cases_for(group):
    path, _, n, prefix, digest = SETS[group]
    if hash_file(path) != digest:
        raise ValueError('unexpected fixture')
    cases = json.loads(path.read_text(encoding='utf8'))
    if [x['id'] for x in cases] != [f'{prefix}{i:02}' for i in range(1, n+1)]:
        raise ValueError('incomplete case set')
    for case in cases:
        notes, fact = case['notes'], case['fact']
        if (len(notes) != len(set(notes)) or not case['answers']
                or (fact is None) != (case['answers'] == ['不知道']) or fact is not None and fact not in notes):
            raise ValueError('invalid answer key')
    return cases


def score_image(case, text):
    if case in ('I01', 'I02'):
        return grade(case, text)
    if case not in ('V01', 'V02') or not isinstance(text, str) or len(text) > 20_000:
        return dict(status='grader_error')
    expected = '2' if case == 'V01' else '4'
    return dict(status='pass' if text.strip() == expected else 'fail', expected=expected)


def request(session, path, data):
    conn = http.client.HTTPConnection('127.0.0.1', int(session['PA_EVAL_PORT']), timeout=115)
    try:
        conn.request('POST', path, json.dumps(data).encode('utf8'),
                     {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + session['PA_EVAL_SESSION']})
        response = conn.getresponse()
        if response.status != 200:
            raise ValueError('local inference error')
        if path == '/v1/embeddings':
            raw = response.read(2*1024*1024+1)
            if len(raw) > 2*1024*1024:
                raise ValueError('unbounded embeddings')
            yield json.loads(raw)
            return
        size = 0
        while line := response.readline(4*1024*1024+1):
            size += len(line)
            if size > 4*1024*1024:
                raise ValueError('unbounded text')
            if line.strip() == b'data: [DONE]':
                return
            if line.startswith(b'data: '):
                yield json.loads(line[6:])
        raise ValueError('incomplete local stream')
    finally:
        conn.close()


class MeasuredModels:
    def __init__(self, session, embedding=None):
        self.chat, self.embedding = session, embedding
        self.nonce = secrets.token_hex(8)
        self.traces = []
        self.batches = []
        self.failures = 0

    def respond(self, path, body):
        try:
            yield from self.handle(path, body)
        except Exception:
            self.failures += 1
            raise

    def handle(self, path, body):
        name = body.get('model')
        embed = self.embedding and name == 'rank-' + self.nonce
        if not embed and name != 'test-' + self.nonce:
            raise ValueError('unexpected caller')
        if path == '/api/show' and set(body) == {'model'}:
            yield {'model_info': {'general.architecture': 'evaluation'},
                   'capabilities': ['embedding'] if embed else ['completion', 'vision']}
            return
        if embed:
            texts = body['input']
            if (path != '/api/embed' or body.get('truncate') is not False or not isinstance(texts, list)
                    or not 2 <= len(texts) <= 17 or not all(isinstance(t,str) and t for t in texts)):
                raise ValueError('invalid batch')
            index = len(self.traces)
            start = time.perf_counter()
            result, = request(self.embedding, '/v1/embeddings',
                              dict(model='evaluation', input=texts, encoding_format='float'))
            data = sorted(result['data'], key=lambda x: x['index'])
            if [d['index'] for d in data] != list(range(len(texts))):
                raise ValueError('incomplete batch')
            self.batches.append(dict(before_answer=index, count=len(texts), input_tokens=result['usage']['prompt_tokens'],
                                     inference_ms=round((time.perf_counter()-start)*1000, 3)))
            yield {'model': name, 'embeddings': [item['embedding'] for item in data]}
            return
        if path != '/api/chat' or body.get('stream') is not True:
            raise ValueError('unexpected route')
        *prefix, message = body['messages']
        if prefix and (len(prefix) != 1 or prefix[0].get('role') != 'system' or 'images' in prefix[0]):
            raise ValueError('unexpected conversation history')
        if message.get('role') != 'user':
            raise ValueError('unexpected role')
        prompt = message['content']
        images = message.get('images', [])
        if not isinstance(images, list) or len(images) != int(self.embedding is None):
            raise ValueError('wrong modality')
        content = prompt
        evidence = []
        if images:
            data = base64.b64decode(images[0], validate=True)
            if not data.startswith(b'\xff\xd8') or not data.endswith(b'\xff\xd9') or len(data) > 768*1024:
                raise ValueError('invalid JPEG')
            content = [{'type': 'image_url', 'image_url': {'url': 'data:image/jpeg;base64,'+images[0]}},
                       {'type': 'text', 'text': prompt}]
        elif '\n用户当前的问题：\n' in prompt and not prompt.startswith('本次没有找到相关记忆。'):
            header = prompt.split('\n用户当前的问题：\n')[0]
            evidence = json.loads(header.split('\n')[-1])
            if not isinstance(evidence, list) or len(evidence)>4:
                raise ValueError('invalid retrieval boundary')
        attempt = 1 + len(self.traces)//4 if images else 1
        args = dict(model='evaluation', stream=True, stream_options=dict(include_usage=True),
                    cache_prompt=False, chat_template_kwargs=dict(enable_thinking=False),
                    temperature=0.2 if images else 0, seed=600+attempt, max_tokens=384 if images else 128,
                    messages=prefix+[dict(role='user', content=content)])
        final, usage = None, {}
        for item in request(self.chat, '/v1/chat/completions', args):
            if item.get('usage'):
                usage = item['usage']
            for choice in item.get('choices', []):
                delta = choice.get('delta', {})
                if delta.get('tool_calls'):
                    raise ValueError('unexpected tool call')
                if delta.get('content'):
                    yield {'message': {'role': 'assistant', 'content': delta['content']}, 'done': False}
                if choice.get('finish_reason'):
                    final = choice['finish_reason']
        if (not final or any(type(usage.get(k)) is not int or usage[k] <= 0
                             for k in ('prompt_tokens', 'completion_tokens'))):
            raise ValueError('missing usage or finish')
        self.traces.append(dict(finish=final, input_tokens=usage['prompt_tokens'], output_tokens=usage['completion_tokens'],
                                evidence=evidence, jpeg_bytes=len(data) if images else 0))
        yield {'message': {'role': 'assistant', 'content': ''}, 'done': True, 'done_reason': final}


def execute(test, models, expected, *, archive=False):
    env = {'PA_LOCAL_FIXTURE': models.nonce}
    if archive:
        env['PA_EVAL_ARCHIVE'] = 'same-owner'
    with local_bridge(models.respond):
        result = go_test([test], ['gateway'], session=env, timeout=1500)
    if (result['exit'] or result['parse_errors'] or models.failures or
            len(result['events']) != expected or len(models.traces) != expected or
            result['tests'].get(test, {}).get('status') != 'pass'):
        tests = [name for name, e in result['tests'].items() if e['status'] != 'pass']
        raise RuntimeError(f"invalid run, code={result['exit']} events={len(result['events'])} "
                           f"calls={len(models.traces)} errors={models.failures} failed={tests[:4]}")
    for row, trace in zip(result['events'], models.traces, strict=True):
        if (result['tests'].get(row['test'], {}).get('status') != 'pass'
                or row['terminal'] not in ('succeeded','failed') or not isinstance(row['output'], str)
                or any(type(row.get(k)) not in (float, int) or not math.isfinite(row[k])
                       for k in ('first_ms', 'complete_ms')) or not 0 <= row['first_ms'] <= row['complete_ms']):
            raise ValueError('incomplete case')
        row.update(trace)
        if execution_failed(row):
            row.update(status='fail', failure_at='execution')
    return result['events']


def execution_failed(row):
    return (row['terminal'] != 'succeeded' or row['finish'] != 'stop'
            or not row['first_ms'] or not row['output'].strip())


def total_if_complete(rows, field):
    """An interrupted upstream may omit its receipt. Never infer zero cost."""
    if any(row[field] is None for row in rows):
        return None
    return sum(row[field] for row in rows)


def describe(rows):
    counts = Counter(row['status'] for row in rows)
    def timing(values):
        if not values:
            return {'n': 0}
        return dict(n=len(values), p50=round(statistics.median(values),3),
                    p95=sorted(values)[math.ceil(.95*len(values))-1], maximum=max(values))
    return dict(strict=rate(counts['pass'], len(rows)), outcomes=dict(counts),
                executions_failed=sum(execution_failed(r) for r in rows),
                first_ms=timing([r['first_ms'] for r in rows if r['first_ms']]),
                complete_ms=timing([r['complete_ms'] for r in rows]),
                input_tokens=total_if_complete(rows, 'input_tokens'),
                output_tokens=total_if_complete(rows, 'output_tokens'))


def vision_report(rows, cold):
    if [(r['id'], r['attempt']) for r in rows] != [(c, k) for k in range(1,4) for c in VISION]:
        raise ValueError('misordered image trials')
    for row in rows:
        if row['variant'] != 'image-chat' or row['route'] or (
                not row['jpeg_bytes'] and not (row.get('failure_at') == 'execution' and row.get('not_dispatched'))):
            raise ValueError('not a standalone image chat')
        if row.get('failure_at') != 'execution':
            row.update(score_image(row['id'], row['output']))
            if row['id'] in ('I01','I02'):
                row['second_read'] = audit_chart(row['id'], row['output'])
    return {'startup_ms': cold, 'rows': rows, 'summary': describe(rows), 'chart_checks': compare_chart_rules()}


def evaluate_vision(args):
    with local_server(args.llama_server, args.vision_model, args.threads, projector=args.projector) as (session, cold):
        models = MeasuredModels(session)
        rows = execute('TestLocalFeatureVision', models, 12)
    return vision_report(rows, cold)


def score_memory(case, row, *, archive=False):
    evidence = row['evidence']
    count = row.get('archive_notes', 0)
    if type(count) is not int or count != (len(ARCHIVE) if archive else 0):
        raise ValueError('archive fixture mismatch')
    if (not isinstance(evidence, list)
            or not all(isinstance(x, str) and (x in case['notes'] or archive and x in ARCHIVE) for x in evidence)
            or len(evidence) > 4 or len(set(evidence)) != len(evidence)):
        raise ValueError('unexpected record at model boundary')
    found = case['fact'] in evidence if case['fact'] else None
    details = dict(supported=found, snippets=len(evidence))
    if archive:
        details['archive_snippets'] = sum(x in ARCHIVE for x in evidence)
    if not isinstance(row.get('output'), str) or len(row['output']) > 20_000:
        return dict(status='grader_error', **details)
    if execution_failed(row):
        return dict(status='fail', failure_at='execution', **details)
    text = re.sub(r'\s+', '', row['output']).replace('：', ':').rstrip('。.!！')
    # A lucky guess with no source is not a grounded success. A longer
    # paraphrase that may be valid is retained for independent inspection.
    if not text or found is False:
        status = 'fail'
    elif text in case['answers']:
        status = 'pass'
    elif text == '不知道':
        status = 'fail'
    else:
        status = 'review'
    return dict(status=status, **details)


def paired_summary(rows, batches):
    stats = {}
    for variant in ('default','hybrid'):
        group = [r for r in rows if r['variant'] == variant]
        support = [r['supported'] for r in group if r['supported'] is not None]
        unknown = [r for r in group if r['supported'] is None]
        stats[variant] = dict(**describe(group), evidence=rate(sum(support),len(support)),
                              abstention=rate(sum(r['status']=='pass' for r in unknown),len(unknown)),
                              snippets=sum(r['snippets'] for r in group),
                              routes=dict(Counter(r['route'] or 'default' for r in group)))
    pairs = Counter()
    for i in range(0,len(rows),2):
        a,b = sorted(rows[i:i+2], key=lambda x:x['variant'])
        if a['id'] != b['id'] or (a['variant'],b['variant']) != ('default','hybrid'):
            raise ValueError('invalid pair')
        x,y = a['status']=='pass',b['status']=='pass'
        pairs[['neither', 'hybrid_only', 'default_only', 'both'][2*x+y]] += 1
    return dict(**stats, strict_pairs=dict(pairs), embedding_calls=len(batches),
                embedding_tokens=total_if_complete(batches, 'input_tokens'))


def check_batches(rows, batches, *, allow_unreported=False):
    seen = set()
    for entry in batches:
        index = entry.get('before_answer')
        duration = entry.get('inference_ms')
        if (type(index) is not int or not 0 <= index < len(rows) or index in seen
                or rows[index]['variant'] != 'hybrid' or rows[index]['route'] not in ('reranked','fallback')
                or type(entry.get('count')) is not int or not 2 <= entry['count'] <= 17
                or not ((type(entry.get('input_tokens')) is int and entry['input_tokens'] >= 1)
                        or (allow_unreported and 'input_tokens' in entry and entry['input_tokens'] is None))
                or type(duration) not in (int,float) or not math.isfinite(duration) or duration <= 0):
            raise ValueError('invalid or unscoped embedding cost')
        seen.add(index)
    if any(r['route']=='reranked' and i not in seen for i,r in enumerate(rows)):
        raise ValueError('unaccounted reranking')


def evaluate_memory(args):
    group = args.cohort
    cases = cases_for(group)
    _, test, _, _, _ = SETS[group]
    with local_server(args.llama_server, args.model, args.threads) as (chat, cold), \
            local_server(args.llama_server, args.embedding_model, args.threads, embedding=True) as (embed, cold_ranker):
        models = MeasuredModels(chat, embed)
        rows = execute(test, models, 2*len(cases), archive=args.archive)
    return memory_report(group, rows, models.batches, cold, cold_ranker, archive=args.archive)


def memory_report(group, rows, batches, cold, cold_ranker, *, native=False, archive=False):
    cases = cases_for(group)
    digest = SETS[group][-1]
    expected = [(case['id'], variant) for i, case in enumerate(cases)
                for variant in (('default', 'hybrid') if i%2 == 0 else ('hybrid', 'default'))]
    if [(r['id'], r['variant']) for r in rows] != expected:
        raise ValueError('misordered memory trials')
    check_batches(rows, batches, allow_unreported=native)
    for i,row in enumerate(rows):
        routes = ('reranked', 'lexical', 'fallback') if row['variant']=='hybrid' else ('',)
        if row['route'] not in routes or row['jpeg_bytes']:
            raise ValueError('wrong retrieval mode')
        row.update(score_memory(cases[i//2], row, archive=archive))
    return {'startup_ms': cold, 'ranker_startup_ms': cold_ranker,
            'batches': batches, 'fixture_sha256': digest, 'rows': rows,
            'archive_notes': len(ARCHIVE) if archive else 0,
            'group': group, 'summary': paired_summary(rows, batches)}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--llama-server', required=True, type=Path)
    p.add_argument('--vision-model', type=Path)
    p.add_argument('--projector', type=Path)
    p.add_argument('--model', type=Path)
    p.add_argument('--embedding-model', type=Path)
    cohort = p.add_mutually_exclusive_group()
    cohort.add_argument('--holdout', dest='cohort', action='store_const', const='holdout',
                        help='Use the first 24 separate memory cases')
    cohort.add_argument('--confirmation', dest='cohort', action='store_const', const='confirmation',
                        help='Use the second 24 separate memory cases')
    cohort.add_argument('--growth', dest='cohort', action='store_const', const='growth',
                        help='Use the 24 archive comparison cases')
    p.add_argument('--archive', action='store_true', help='Seed 768 older notes per device before the memory trials')
    p.set_defaults(cohort='development')
    p.add_argument('--threads', type=int, default=4)
    p.add_argument('--output', type=Path, required=True)
    args = p.parse_args()
    if (bool(args.vision_model) != bool(args.projector) or bool(args.model) != bool(args.embedding_model)
            or not (args.vision_model or args.model) or ((args.archive or args.cohort!='development') and not args.model)):
        p.error('Supply the vision/projector pair, text/embedding pair or both')
    if args.output.exists() or args.output.suffix != '.json':
        p.error('Choose an unused JSON path')
    report = dict(schema=2, source=source_revision(), threads=args.threads, transport='Go HTTP handlers via httptest, local Ollama adapter to llama.cpp CPU',
                  hashes={k:hash_file(v) for k,v in vars(args).items() if isinstance(v, Path) and k!='output'})
    if args.vision_model:
        report['vision'] = evaluate_vision(args)
    if args.model:
        report['memory'] = evaluate_memory(args)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open('x', encoding='utf8') as out:
        json.dump(report,out,indent=2,ensure_ascii=False,allow_nan=False)
        out.write('\n')
    for group in ('vision', 'memory'):
        if group not in report:
            continue
        rows = report[group]['rows']
        print(group, sum(row['status']=='pass' for row in rows), '/', len(rows))


if __name__ == '__main__':
    main()
