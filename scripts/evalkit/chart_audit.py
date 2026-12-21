"""A second opinion for the two synthetic spending charts only.

Keep the registered grade in each report. These extra checks can flag a
contradiction or correct formatting issues, but never replace that grade.
"""
from collections import Counter
from decimal import Decimal
import re

from .calibration import grade
from .chart_cases import labelled
from .checks import grade_chart
from .grading import decision, normalize

LABEL = r"(?:餐饮|日用|交通)"
NUMBER = r"(?<![\d.])\d{1,8}(?:\.\d{1,4})?(?![\d.])"
EQUATION = re.compile(rf"({NUMBER})(?:元)?(?:-|减去|减)({NUMBER})(?:元)?(?:=|等于)({NUMBER})(?:元)?")
PAIR = re.compile(rf"({NUMBER})元(?:和|与)({NUMBER})元[,:]?(?:(?!{LABEL})[^。！?？;\n\d]){{0,26}}"
                  rf"(?:相差|差额为|差值为)({NUMBER})元")


def audit_chart(case, answer):
    if case not in ('I01', 'I02') or not isinstance(answer, str) or len(answer) > 20_000:
        return dict(status='grader_error')
    hidden = case == 'I02'
    allowed = {42, 30} if hidden else {42, 30, 18}
    text = normalize(answer)
    errors, review = [], []
    # Narrow formatting normalisation. Do not unquote whole paragraphs or
    # erase minus signs. A quoted category still owns its following value.
    text = re.sub(rf"""[“"'‘「『]({LABEL})[”"'’」』]""", r"\1", text)
    text = re.sub(r"饮食(?=类|支出|金额)", "餐饮", text)
    text = re.sub(rf"({LABEL})(?:类)?,其金额(?=[是为:]\d)", r"\1金额", text)
    text = re.sub(rf"({LABEL}(?:支出|金额|的|为|是|类|:){{0,6}}\d+(?:\.\d+)?元),"
                  r"(?=最高[。!\n]|最高$)", r"\1", text)
    text = re.sub(rf"({LABEL})(?:类别|类|支出|的|金额|费用|项目|项|条目|对应|数值|消费|花费){{1,8}}"
                  r"(?=(?:为|是|[:=])?\d|比|(?:多|少|高出|低)了?\d|等于)", r"\1", text)
    text = re.sub(rf"({LABEL})=(?=\d)", r"\1为", text)
    # For a bare comparison the old grader still requires the requested
    # difference. Remove a secondary value only after both sides are bound.
    def validate(match):
        a, b, delta = map(Decimal, match.groups())
        if a not in allowed or b not in allowed or a == b:
            errors.append('计算引用了不可见或重复的金额')
        elif delta != (a-b if match.re is EQUATION else abs(a-b)):
            errors.append('算式或比较中的金额与结果矛盾')
        elif {a, b} == {42, 18}:
            return '(42元-18元=24元)'
        elif match.re is PAIR:
            return f'({a}元和{b}元差额已核对)'
        else:
            # A correct subtraction may still refer to the wrong category.
            review.append('额外算式需要核对类别')
        return match[0]

    text = PAIR.sub(validate, text)
    text = EQUATION.sub(validate, text)
    for left, direct, adjacent in re.findall(rf"({LABEL})(?:(?:等于|=)({LABEL})|与({LABEL})(?:相同|一样))", text):
        if left != (direct or adjacent):
            errors.append('图中不同类别不等高')
    if re.search(r'实际购买的是|已知商品是|确定购买了(?:一|两|\d)|商品明细为', text):
        errors.append('画面不支持具体商品结论')
    if re.search(r'也许买了|可能买了|也许购买了|商品可能[是为]|交通可能是退款', text):
        review.append('额外的推测需要复核')
        text = re.sub(r'(?:可能|也许)买了', '推测', text)
    if not hidden and re.search(r'不能精确到任何具体数值|无法比较到精确值|(?:差额|差值)仍?无法确定', text):
        review.append('精确数字与保留意见可能矛盾')
    if hidden:
        # The traffic bar is strictly lower than the visible 30 yuan bar.
        # "30 to 42" reuses two valid labels and evades point-value checks.
        # Do not guess the subject when it is a pronoun or an unrelated range.
        interval = re.compile(rf'({NUMBER})元?(?:至|到|和|与|~|～|[-–—])({NUMBER})元(?:之间)?')
        for sentence in re.split(r'[。!?！？;\n]', text):
            for match in interval.finditer(sentence):
                prefix = sentence[:match.start()]
                if not re.search(r'(?:介于|界于|位于|在|范围|区间|估计|约)$', prefix) and '之间' not in match[0]:
                    continue
                low = min(Decimal(match[1]), Decimal(match[2]))
                if low < 30:
                    continue
                if re.search(r'交通[”」"]?(?:的|金额|支出|柱体|柱高|高度|应|可能|介于|界于|位于|在|约|为|是|范围|区间){1,8}$', prefix):
                    errors.append('交通柱低于日用，金额范围矛盾')
                elif '交通' in prefix:
                    review.append('遮挡图含高于交通柱的数值区间，需核实比较对象')
    base = grade_chart(text, hidden)
    return decision(base['breakdown'], base['critical'] + errors, base['review'] + review, base['facts'])


def compare_chart_rules():
    cases = list(labelled())
    if len(cases) != 54 or len({(case, answer) for _, case, _, answer in cases}) != len(cases):
        raise ValueError('missing or duplicate chart contrasts')
    report = {}
    for name, evaluate in (('registered', grade), ('second_read', audit_chart)):
        counts = Counter()
        mistakes = []
        for key, case, expected, text in cases:
            got = evaluate(case, text)['status']
            counts[expected, got] += 1
            if got != expected:
                mistakes.append(key)
        report[name] = dict(total=len(cases), matching=len(cases)-len(mistakes), mistakes=mistakes,
                            by_label={label: {status: counts[label, status]
                                              for status in ('pass','fail','review','grader_error')}
                                      for label in ('pass','fail','review')})
    return report
