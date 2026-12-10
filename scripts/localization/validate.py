#!/usr/bin/env python3
"""Validate Catalog structure, typed accessors, locales and printf argument contracts.

--require-complete is the release gate. Missing translations are never filled with English.
"""
import argparse
import collections
import json
import re
from pathlib import Path
import generate
ROOT = Path(__file__).resolve().parents[2]
CATALOGS = [ROOT / 'Packages/WalavideoCore/Sources/WalavideoCore/Resources/Localizable.xcstrings',
            ROOT / 'App/Resources/InfoPlist.xcstrings',
            ROOT / 'TachieSettings/Resources/InfoPlist.xcstrings']
FORMAT = re.compile(r'%(?:(\d+)\$)?[-+ #0]*(?:\d+)?(?:\.\d+)?(?:hh|ll|h|l|L|z|t|j)?([@diuoxXfFeEgGaAcCsSp%])')

def contract(value):
    result = collections.Counter()
    index = 0
    for match in FORMAT.finditer(value):
        position, kind = match.groups()
        if kind == '%':
            continue
        index += 1
        result[(int(position) if position else index, kind)] += 1
    return result

def extension_symbols(source):
    symbols = set()
    for match in re.finditer(r'\bextension\s+WStrings\s*\{', source):
        start = match.end()
        depth = 1
        for index in range(start, len(source)):
            if source[index] == '{': depth += 1
            elif source[index] == '}':
                depth -= 1
                if depth == 0:
                    symbols.update(re.findall(r'\bstatic\s+(?:var|func)\s+(\w+)', source[start:index]))
                    break
    return symbols

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--require-complete', action='store_true')
    parser.add_argument('--write-report', action='store_true')
    args = parser.parse_args()
    locales = json.loads((ROOT / 'scripts/localization/locales.json').read_text())['targetLocales']
    missing = {locale: [] for locale in locales}
    counts = collections.Counter()
    errors = []
    total = 0
    for path in CATALOGS:
        catalog = json.loads(path.read_text())
        if catalog['sourceLanguage'] != 'ja': errors.append(f'{path}: source must be ja')
        for key, entry in catalog['strings'].items():
            if entry.get('shouldTranslate') is False: continue
            units = entry.get('localizations', {})
            source = units.get('ja', {}).get('stringUnit', {}).get('value')
            if not source:
                errors.append(f'{path.name}/{key}: missing Japanese source')
                continue
            total += 1
            for locale in locales:
                unit = units.get(locale, {}).get('stringUnit')
                # A count string gives each plural form of a language its own unit.
                plural = units.get(locale, {}).get('variations', {}).get('plural', {})
                forms = [form['stringUnit'] for form in plural.values()] if not unit else [unit]
                if not forms or any(not form.get('value', '').strip() for form in forms):
                    missing[locale].append(key)
                    continue
                counts[locale] += 1
                for form in forms:
                    if contract(form['value']) != contract(source):
                        errors.append(f'{path.name}/{key}/{locale}: format mismatch {contract(source)} != {contract(form["value"])}')
                value = ''.join(form['value'] for form in forms)
                if value.count('\u2068') != value.count('\u2069'):
                    errors.append(f'{path.name}/{key}/{locale}: unbalanced bidi isolates')
                if any(x in value for x in ['```', 'As an AI', 'Japanese reference:', 'I cannot translate']):
                    errors.append(f'{path.name}/{key}/{locale}: generated response contamination')
                if locale not in ['ja', 'zh-Hans', 'zh-Hant', 'zh-Hant-HK'] and re.search('[ぁ-ゖァ-ヺ]', value):
                    errors.append(f'{path.name}/{key}/{locale}: Japanese kana in translation')
    if generate.OUTPUT.read_text() != generate.render(): errors.append('WStrings.swift is stale: run generate.py')
    manifest = json.loads(generate.MANIFEST.read_text())
    keys = {row['key'] for row in manifest}
    runtime = json.loads(CATALOGS[0].read_text())['strings']
    if keys != set(runtime): errors.append('Accessor/catalog key mismatch')
    if len(keys) != len(manifest): errors.append('Duplicate accessor key')
    symbols = {row['symbol'] for row in manifest}
    if len(symbols) != len(manifest): errors.append('Duplicate accessor symbol')
    for path in (ROOT / 'Packages/WalavideoCore/Sources').rglob('*.swift'):
        symbols.update(extension_symbols(path.read_text()))
    for directory in ['App', 'Packages/WalavideoCore/Sources']:
        for path in (ROOT / directory).rglob('*.swift'):
            if path.name == 'WStrings.swift': continue
            for symbol in re.findall(r'WStrings\.(\w+)', path.read_text()):
                if symbol not in symbols: errors.append(f'{path}: unknown accessor {symbol}')
    summary = {'targetLocales': len(locales), 'translatableStrings': total,
               'entriesPresent': sum(counts.values()),
               'entriesMissing': sum(map(len,missing.values())),
               'locales': {l: {'present': counts[l], 'missing': len(missing[l]), 'missingKeys': missing[l]} for l in locales}}
    if args.write_report:
        (ROOT / 'scripts/localization/coverage.json').write_text(json.dumps(summary,ensure_ascii=False,indent=2)+'\n')
        lines = ['# ローカライズ進捗', '',
                 '未翻訳を英語や日本語のコピーで埋めて翻訳済みとは扱わない。文字列がない場合はFoundationの基準言語フォールバックを使う。翻訳内容・レイアウトのリリース承認を意味する表ではない。', '',
                 f"対象は{len(locales)}言語・地域、翻訳対象{total}キー。登録済み{sum(counts.values())}、未登録{sum(map(len,missing.values()))}。", '',
                 '|言語・地域|登録|未登録|', '|---|---:|---:|']
        for l in locales: lines.append(f'|{l}|{counts[l]}|{len(missing[l])}|')
        lines += ['', '未翻訳の全キーは `scripts/localization/coverage.json`。`python3 scripts/localization/validate.py --require-complete` が全言語完成のゲート。登録数の検査であり、訳文の品質・画面検証・デザイン承認とは別に扱う。', '']
        (ROOT / 'docs/engineering/localization-coverage.md').write_text('\n'.join(lines))
    for error in errors: print('ERROR:',error)
    print(f'{len(locales)} locales; {total} strings; {sum(counts.values())} entries; {sum(map(len,missing.values()))} missing; {len(errors)} structural errors')
    raise SystemExit(bool(errors) or (args.require_complete and any(missing.values())))

if __name__ == '__main__': main()
