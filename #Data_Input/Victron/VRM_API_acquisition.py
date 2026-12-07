#!/usr/bin/env python3
"""VRM API measurement acquisition

Purpose      Collect historical statistics and optional native Graph measurements
             for producer reconstruction and component identification in MATLAB.
Thesis       Modelling and Sizing of Community Battery Storage for
             Peer-to-Peer Energy Sharing (Bachelor's thesis)
Author       Andreas Schriefl, University of Klagenfurt
Development  September–December 2026

Run          Python 3.9+ (standard library). Use --help for the available options.
             Place this script in #Data_Input/Victron. Run with --thesis for the
             reproducible V6 statistics and native component acquisition (also the no-argument default).
             Rerun the same command to resume. Custom interactive exports remain available.
Input        Read-only VRM responses or previous exports from the same installation.
             Use --reuse with a ZIP or directory.
             --offline disables live requests.
Output       A timestamped VRM_API_Export_* folder, or the directory set by --output.
             Raw_JSON retains response bytes. VRM_Stats_Raw.csv, VRM_Request_Audit.csv
             and VRM_Series_Audit.csv are the inputs required by VRM_API_preprocessing.m.
             VRM_Output_Index.csv describes the export contents.
Conventions  Interactive periods use local calendar dates and times (Europe/Vienna
             when available). Stored UTC windows include the start and exclude the end.
             Statistics retain the requested interval.
             Graph retains native timestamps.
Quality      Audits distinguish missing series, empty responses, invalid responses,
             duplicates, off-grid timestamps and rows outside the requested window.
             Acquisition preserves returned values and units without zero filling.
AI support   AI tools assisted with restructuring this script, documenting the
             acquisition and audit logic, implementing the output index and
             checking export compatibility and implementing interactive period selection.
"""
import argparse
import csv
import getpass
import json
import math
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from calendar import monthrange
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError
from contextlib import ExitStack
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

UTC = timezone.utc
DAY = timedelta(days=1)

# 1. Query catalogue and stable CSV schemas

@dataclass(frozen=True)
class Group:
    name: str
    codes: tuple = ()
    kind: str = 'Stats'
    instance: str = ''
    interval: str = '15mins'
    grouped: bool = False
    stat_type: str = 'custom'
    historical: bool = False


def stats(name, codes='', *, grouped=False, stat_type='custom', interval='15mins', historical=False):
    return Group(name, tuple(codes.split()), interval=interval, grouped=grouped,
                 stat_type=stat_type, historical=historical)


def graph(name, instance, codes):
    return Group(name, tuple(codes.split()), 'Graph', str(instance), 'native')


# Same request shapes and code spelling as the successful energy and extended exports.
# Group names intentionally match the previous raw JSON filenames.
CATALOG = {g.name: g for g in [
    stats('EnergyCore', 'dYU dH22 dH21 SOC bs t1 t3 t5 t7', historical=True),
    stats('Allocations', stat_type='kwh', historical=True),
    stats('PVDeltaInstances', 'dpE', grouped=True, historical=True),
    stats('GridDeltaInstances', 'dgb dgs', grouped=True, historical=True),
    stats('LoadConsumption', 'consumption'),
    stats('LoadPhases', 'a1 a2 a3 o1 o2 o3'),
    stats('LoadType', stat_type='consumption'),
    stats('LoadMeterDelta', 'daE', grouped=True, historical=True),
    stats('PVCounterInstances', 'pf pE1 pE2 pE3', grouped=True),
    stats('PVPowerInstances', 'pP1 pP2 pP3', grouped=True),
    stats('GridCounters', 'gf gr g1f g1r g2f g2r g3f g3r', grouped=True),
    stats('SystemPower', 'g1 g2 g3 Pi Pi2 Pi3 P P2 P3 Pdc bp vp'),
    stats('MultiEnergy', 't1 t2 t3 t4 t5 t6 t7 t8 t9 t10'),
    stats('MultiPower', 'IP1 IP2 IP3 OP1 OP2 OP3 CV CI'),
    stats('MPPT', 'dYU YU YT YY PVP ScW ScV ScI PVP0 PVP1 PVP2 PVP3'),
    stats('Battery', 'dH22 dH21 H22 H21 SOC SOH ca V I BT CE mcc mdc McV mcV'),
    stats('ESSSettings', 'bs ssl H4ms H4as H4bs H4sp H4of H4pf v sl'),
    stats('LoadHourly', 'consumption a1 a2 a3 o1 o2 o3', interval='hours'),
    graph('GraphSystem', 0, 'a1 a2 a3 o1 o2 o3 g1 g2 g3 Pi Pi2 Pi3 P P2 P3 Pdc bp vp bs'),
    graph('GraphMulti', 276, 't1 t3 t5 t7 t9 t10 IP1 IP2 IP3 OP1 OP2 OP3 CV CI S'),
    graph('GraphMPPT', 0, 'YU YT YY PVP ScW ScV ScI PVP0 PVP1 PVP2 PVP3 PVV0 PVV1 PVV2 PVV3'),
    graph('GraphBattery', 512, 'H22 H21 SOC SOH ca V I BT CE mcc mdc mvc McV mcV McT mcT'),
    graph('GraphGrid30', 30, 'gf gr g1f g1r g2f g2r g3f g3r g1p g2p g3p'),
    graph('GraphGrid47', 47, 'g1p g1v g1c'),
    *[graph('GraphPV'+str(i), i, 'dpE pf pE1 pE2 pE3 pP1 pP2 pP3') for i in (20,40,334,335)],
]}

# Device channels consumed by the component models and their balance diagnostics.
# System-level power provides independent reference channels in the same export.
THESIS_GRAPH = {
    'GraphMulti': 'IP1 IP2 IP3 OP1 OP2 OP3 CV CI'.split(),
    'GraphMPPT': 'PVP ScW ScV ScI'.split(),
    'GraphBattery': 'V I SOC'.split(),
    'GraphSystem': ['bp'],
}
THESIS_RECEIPT = 'VRM_Thesis_Acquisition.json'

RAW_FIELDS = ['Timestamp_ms','TimeUTC','Kind','Interval','Group','Code','Instance',
              'Value','Min','Max','RowLength','SeriesPath','Description','Format','Window','JSONFile']
AUDIT_FIELDS = ['Group','Kind','Interval','StartUTC','EndUTCExclusive','Status','Series','Rows','JSONFile','Source','Error']
SERIES_FIELDS = ['Group','Kind','Interval','Code','Instance','SeriesPath','StartUTC','EndUTCExclusive',
                 'ExpectedBins','ReturnedRows','NonNullRows','NumericRows','DuplicateRows','OutsideWindow',
                 'OffGrid','FirstUTC','LastUTC','MinStep_s','MaxStep_s','Status','JSONFile']


# 2. Timestamp and response decoding


def utc_ms(d):
    """Convert an aware UTC boundary to Unix milliseconds."""
    return int(d.timestamp()) * 1000


def iso_ms(ms):
    return datetime.fromtimestamp(ms/1000, UTC).isoformat(timespec='milliseconds').replace('+00:00','Z')


def epoch_ms(value):
    """Accept integral Unix seconds or milliseconds within the supported date range."""
    if isinstance(value, bool) or not isinstance(value, (int,float)) or not math.isfinite(value) or int(value) != value:
        raise ValueError(f'Invalid timestamp: {value!r}')
    if 946684800 <= value <= 4102444800:
        return int(value)*1000
    if 946684800000 <= value <= 4102444800000:
        return int(value)
    raise ValueError(f'Unsupported timestamp: {value!r}')


def decode(blob):
    obj = json.loads(blob.decode('utf-8-sig'))
    # Some VRM endpoints and legacy PowerShell exports wrap the JSON in a string.
    for _ in range(3):
        if isinstance(obj, str):
            obj = json.loads(obj)
        else:
            break
    if not isinstance(obj, dict) or obj.get('success') is not True or 'records' not in obj:
        raise ValueError('API did not return a successful records object')
    return obj


def identify(name):
    """Recover the channel group and UTC bounds from current or legacy filenames."""
    m = re.fullmatch(r'(\d{4}-\d{2}-\d{2})_to_(\d{4}-\d{2}-\d{2})_exclusive\.json', name)
    if m:
        return CATALOG['EnergyCore'], cli_boundary(m[1]), cli_boundary(m[2])
    m = re.fullmatch(r'(.+)_(\d{8}(?:T\d{6}Z)?)_(\d{8}(?:T\d{6}Z)?)\.json', name)
    if not m or m[1] not in CATALOG:
        return None
    def parse_stamp(value):
        fmt = '%Y%m%dT%H%M%SZ' if 'T' in value else '%Y%m%d'
        return datetime.strptime(value, fmt).replace(tzinfo=UTC)
    return CATALOG[m[1]], parse_stamp(m[2]), parse_stamp(m[3])


def filename(g,a,b):
    fmt = '%Y%m%d' if a.time() == b.time() == datetime.min.time() else '%Y%m%dT%H%M%SZ'
    return f'{g.name}_{a.strftime(fmt)}_{b.strftime(fmt)}.json'


def series(obj,g):
    """Yield a common series representation for Stats, grouped Stats and Graph responses."""
    rec = obj['records']
    if rec is False or rec is None:
        return
    def emit(mapping,instance,path,meta=None):
        if not isinstance(mapping,dict):
            raise ValueError('Unexpected series mapping')
        for k,rows in mapping.items():
            md = (meta or {}).get(k,{})
            code = md.get('code',k) if g.kind=='Graph' else k
            if rows is False or rows is None:
                rows=[]
            if not isinstance(rows,list):
                raise ValueError(f'Unexpected series type: {path}/{k}')
            yield str(code), str(instance), f'{path}/{k}', rows, md
    if g.kind=='Graph':
        if not isinstance(rec,dict):
            raise ValueError('Unexpected Graph records')
        if rec.get('data') in (None,False):
            return
        actual = rec.get('instance',g.instance)
        if str(actual)!=g.instance:
            raise ValueError(f'Unexpected Graph instance: {actual}')
        yield from emit(rec['data'],actual,'records/data',rec.get('meta',{}))
    elif g.grouped:
        if not isinstance(rec,list):
            if rec=={}:
                return
            raise ValueError('Expected instance-grouped records array')
        for i,r in enumerate(rec):
            if not isinstance(r,dict) or 'instance' not in r or 'stats' not in r:
                raise ValueError('Missing actual device instance or stats')
            inst=str(r['instance'])
            if not inst.isdigit():
                raise ValueError(f'Invalid instance: {inst}')
            yield from emit(r['stats'],inst,f'records/{i}/stats')
    else:
        yield from emit(rec,'','records')


def validate(obj,g):
    # Structural checks only. Physical validity is a subsequent MATLAB task.
    for code,inst,path,rows,md in series(obj,g):
        for row in rows:
            if not isinstance(row,list) or len(row)<2:
                raise ValueError(f'Invalid row in {path}')
            epoch_ms(row[0])


def scalar(v):
    if v is None:
        return ''
    if isinstance(v,(dict,list,bool)):
        return json.dumps(v,ensure_ascii=False,separators=(',',':'))
    return v


# 3. Raw-response storage and reuse


def atomic_write(path,blob):
    temp=path.with_suffix(path.suffix+'.tmp')
    temp.write_bytes(blob)
    temp.replace(path)


def import_old(paths,raw,sources):
    """Copy usable responses from prior exports and detect conflicts for the same window."""
    def record_site(text):
        site = text.strip().lstrip('\ufeff')
        path = raw.parent/'Installation_ID.txt'
        if not site.isdigit() or (path.is_file() and path.read_text().strip() != site):
            raise ValueError('Installation ID in the reused raw archive conflicts with the destination.')
        atomic_write(path,(site+'\n').encode())
    def add(name,blob,origin):
        info=identify(name)
        if not info:
            return 0
        g,a,b=info
        dest=raw/filename(g,a,b)
        # Do not silently overwrite earlier historical responses.
        try:
            validate(decode(blob),g)
        except (ValueError,TypeError,KeyError) as e:
            print(f'  Cannot reuse {name}: {e}',file=sys.stderr)
            return 0
        if dest.exists():
            if decode(dest.read_bytes()) != decode(blob):
                raise ValueError(f'Conflicting responses for {dest.name}; use a fresh output folder and choose one source.')
            return 0
        atomic_write(dest,blob)
        sources[dest.name]=origin
        return 1
    for p in paths:
        p=Path(p)
        count=0
        if p.is_file() and zipfile.is_zipfile(p):
            with zipfile.ZipFile(p) as z:
                for n in z.namelist():
                    if Path(n).name == 'Installation_ID.txt':
                        record_site(z.read(n).decode('utf-8-sig'))
                for n in z.namelist():
                    if '/Raw_JSON/' in '/'+n and identify(Path(n).name):
                        count+=add(Path(n).name,z.read(n),f'{p.name}:{n}')
        elif p.is_dir():
            folder=p if p.name=='Raw_JSON' else p/'Raw_JSON'
            site_file=folder.parent/'Installation_ID.txt'
            if site_file.is_file():
                record_site(site_file.read_text(encoding='utf-8-sig'))
            if not folder.is_dir():
                raise ValueError(f'No Raw_JSON folder in {p}')
            for f in sorted(folder.glob('*.json')):
                if identify(f.name):
                    count+=add(f.name,f.read_bytes(),str(f))
        else:
            raise ValueError(f'Not an export ZIP or directory: {p}')
        print(f'Reused {count} original responses from {p.name}',flush=True)


def inventory(raw):
    """Record each recognised raw response, including validation failures for the audits."""
    result=[]
    for f in sorted(raw.glob('*.json')):
        info=identify(f.name)
        if info:
            g,a,b=info
            try:
                obj=decode(f.read_bytes())
                validate(obj,g)
                result.append((g,a,b,f,''))
            except (ValueError,TypeError,KeyError) as e:
                result.append((g,a,b,f,str(e)))
    return result


# 4. Request planning and live acquisition


def uncovered(a,b,covered):
    """Yield gaps in the union of previously validated request windows."""
    cursor=a
    for lo,hi in sorted(covered):
        if hi<=cursor or lo>=b:
            continue
        if lo>cursor:
            yield cursor,min(lo,b)
        cursor=max(cursor,hi)
        if cursor>=b:
            return
    if cursor<b:
        yield cursor,b


def query_url(site,g,a,b):
    """Convert the exclusive upper bound to the inclusive last second expected by VRM."""
    pairs=[('start',str(utc_ms(a)//1000)),('end',str(utc_ms(b)//1000-1))]
    if g.kind=='Graph':
        endpoint='widgets/Graph'
        pairs += [('instance',g.instance)]
    else:
        endpoint='stats'
        pairs += [('type',g.stat_type),('interval',g.interval)]
        if g.grouped:
            pairs.append(('show_instance','1'))
    pairs += [('attributeCodes[]',c) for c in g.codes]
    return f'https://vrmapi.victronenergy.com/v2/installations/{site}/{endpoint}?'+urllib.parse.urlencode(pairs)


def acquire(out,raw,sources,plan,args):
    """Fetch missing windows, persist response bytes, and log each attempted request."""
    if not plan:
        print('No missing request windows. No credentials needed.')
        return
    site=input('VRM Installation ID: ').strip()
    if not site.isdigit():
        raise ValueError('Installation ID must be numeric.')
    site_file=out/'Installation_ID.txt'
    if site_file.exists() and site_file.read_text().strip()!=site:
        raise ValueError('Output belongs to a different installation.')
    site_file.write_text(site+'\n')
    token=getpass.getpass('VRM Access Token: ').strip()
    if not token:
        raise ValueError('Empty access token.')
    log=out/'VRM_Request_Log.csv'
    new=not log.exists()
    with log.open('a',encoding='utf-8-sig' if new else 'utf-8',newline='') as h:
        w=csv.writer(h)
        if new:
            w.writerow(['Group','StartUTC','EndUTCExclusive','HTTPStatus','Status','JSONFile'])
        for i,(g,a,b) in enumerate(plan,1):
            name=filename(g,a,b)
            status=''
            http=''
            blob=None
            print(f'[{i}/{len(plan)}] {g.name} | {a} to {b}',flush=True)
            try:
                req=urllib.request.Request(query_url(site,g,a,b),headers={'X-Authorization':'Token '+token,'Accept':'application/json'})
                with urllib.request.urlopen(req,timeout=120) as r:
                    http=r.status
                    blob=r.read()
                # Store original bytes, including any response that cannot be parsed.
                atomic_write(raw/name,blob)
                sources[name]='Live API'
                validate(decode(blob),g)
                status='OK'
            except urllib.error.HTTPError as e:
                http=e.code
                status='HTTP error'
                # Preserve the error body separately; never save the token or request headers.
                atomic_write(out/(name+'.error'),e.read())
                if e.code in (401,403,429):
                    print(f'HTTP {e.code}: stopping; rerun with --output to resume.',file=sys.stderr)
                else:
                    print(f'HTTP {e.code}: window failed; continuing.',file=sys.stderr)
            except (OSError,ValueError,TypeError,KeyError) as e:
                status='Request or parsing error'
                print(str(e),file=sys.stderr)
            finally:
                w.writerow([g.name,boundary_text(a),boundary_text(b),http,status,name])
                h.flush()
            if http in (401,403,429):
                break
            if i<len(plan):
                time.sleep(args.delay)


# 5. MATLAB input tables and acquisition audits


def export_tables(out,raw,sources,check_native=False):
    """Regenerate raw tables and request/series audits from the stored JSON files."""
    files=inventory(raw)
    totals={'Stats':0,'Graph':0}
    failed=0
    native_days = {(name, code): set() for name, codes in THESIS_GRAPH.items() for code in codes}
    # Rebuild from immutable JSON on every run: no duplicate appends on resume.
    names=['VRM_Stats_Raw.csv','VRM_Graph_Raw.csv','VRM_Request_Audit.csv','VRM_Series_Audit.csv']
    paths=[out/(n+'.tmp') for n in names]
    with ExitStack() as stack:
        handles = [stack.enter_context(path.open('w', encoding='utf-8-sig', newline=''))
                   for path in paths]
        stats_writer = csv.writer(handles[0])
        graph_writer = csv.writer(handles[1])
        stats_writer.writerow(RAW_FIELDS)
        graph_writer.writerow(RAW_FIELDS)
        request_writer = csv.DictWriter(handles[2], fieldnames=AUDIT_FIELDS)
        series_writer = csv.DictWriter(handles[3], fieldnames=SERIES_FIELDS)
        request_writer.writeheader()
        series_writer.writeheader()
        for g,a,b,f,err in files:
            common=dict(Group=g.name,Kind=g.kind,Interval=g.interval,StartUTC=boundary_text(a),EndUTCExclusive=boundary_text(b),JSONFile=f.name)
            audit=dict(common,Source=sources.get(f.name,'Existing raw file'),Error=err,Series=0,Rows=0)
            if err:
                request_writer.writerow(dict(audit,Status='Invalid response'))
                failed+=1
                continue
            obj=decode(f.read_bytes())
            found=set()
            series_count=0
            row_count=0
            grid = {'15mins': 900000, 'hours': 3600000}.get(g.interval)
            lo,hi=utc_ms(a),utc_ms(b)
            expected=((hi + grid - 1)//grid - (lo + grid - 1)//grid) if grid else ''
            writer=graph_writer if g.kind=='Graph' else stats_writer
            time_cache={}
            window=f'{boundary_text(a)}/{boundary_text(b)}'
            for code,inst,path,rows,md in series(obj,g):
                found.add(code)
                series_count+=1
                row_count+=len(rows)
                timestamps=[]
                check_series = check_native and (g.name,code) in native_days
                valid_times = [] if check_series else None
                non_null_rows=0
                numeric_rows=0
                outside_window=0
                off_grid=0
                for r in rows:
                    ms=epoch_ms(r[0])
                    timestamps.append(ms)
                    non_null_rows+=r[1] is not None
                    numeric = isinstance(r[1],(int,float)) and not isinstance(r[1],bool) and math.isfinite(r[1])
                    numeric_rows += numeric
                    if check_series and numeric and lo <= ms < hi:
                        valid_times.append(ms)
                    outside_window+=not lo<=ms<hi
                    off_grid+=bool(grid and ms%grid)
                    if ms not in time_cache:
                        time_cache[ms]=iso_ms(ms)
                    writer.writerow([ms,time_cache[ms],g.kind,g.interval,g.name,code,inst,scalar(r[1]),
                        scalar(r[2]) if len(r)>2 else '',scalar(r[3]) if len(r)>3 else '',len(r),path,
                        md.get('description',''),md.get('formatWithUnit',''),window,f.name])
                if check_series:
                    valid_times = sorted(set(valid_times))
                    for prev, current in zip(valid_times, valid_times[1:]):
                        if 50000 <= current - prev <= 70000:
                            native_days[g.name,code].add(current // 86400000)
                unique=sorted(set(timestamps))
                steps=[(y-x)/1000 for x,y in zip(unique,unique[1:])]
                series_writer.writerow(dict(common,Code=code,Instance=inst,SeriesPath=path,ExpectedBins=expected,ReturnedRows=len(rows),
                    NonNullRows=non_null_rows,NumericRows=numeric_rows,DuplicateRows=len(rows)-len(unique),OutsideWindow=outside_window,OffGrid=off_grid,
                    FirstUTC=iso_ms(unique[0]) if unique else '',LastUTC=iso_ms(unique[-1]) if unique else '',
                    MinStep_s=min(steps) if steps else '',MaxStep_s=max(steps) if steps else '',Status='Returned' if rows else 'No records'))
            # Missing attributes remain absent, not artificial zero rows.
            for code in sorted(set(g.codes)-found):
                series_writer.writerow(dict(common,Code=code,Instance=g.instance,ExpectedBins=expected,ReturnedRows=0,NonNullRows=0,NumericRows=0,Status='Not returned'))
            request_writer.writerow(dict(audit,Status='Returned' if row_count else 'No records',Series=series_count,Rows=row_count))
            totals[g.kind]+=row_count
    # Close all temporary tables before publishing them under the MATLAB filenames.
    for p,n in zip(paths,names):
        p.replace(out/n)
    print(f"Exported {totals['Stats']:,} statistics rows and {totals['Graph']:,} Graph rows; invalid responses: {failed}.",flush=True)
    return native_days


def write_pending(out, windows):
    """Publish a complete snapshot before acquisition and refresh it after export."""
    path = out / 'VRM_Pending_Requests.csv'
    temp = path.with_suffix('.csv.tmp')
    with temp.open('w', encoding='utf-8-sig', newline='') as handle:
        writer = csv.writer(handle)
        writer.writerow(['Group', 'Kind', 'StartUTC', 'EndUTCExclusive'])
        writer.writerows((group.name, group.kind, boundary_text(start), boundary_text(end)) for group, start, end in windows)
    temp.replace(path)


def write_output_index(out):
    """Describe the files available in this export, including optional live-run files."""
    outputs = [
        ('Raw_JSON', 'Source', 'Stored VRM response bodies; one file per group and UTC window.'),
        ('VRM_Stats_Raw.csv', 'Measurements', 'One row per returned statistics sample.'),
        ('VRM_Graph_Raw.csv', 'Measurements', 'One row per native Graph sample; header only if none.'),
        ('VRM_Request_Audit.csv', 'Audit', 'One row per recognised stored response, including invalid responses.'),
        ('VRM_Series_Audit.csv', 'Audit', 'Channel identity, record counts, timing and missing attributes.'),
        ('VRM_Pending_Requests.csv', 'Plan', 'Planned windows that still lack a structurally valid response.'),
        ('VRM_Query_Groups.csv', 'Plan', 'Available groups, requested codes and selection for this invocation.'),
        (THESIS_RECEIPT, 'Audit', 'Completed V6 thesis request plan and native channel coverage.'),
        ('VRM_Sources.json', 'Provenance', 'Raw filenames and recorded acquisition or reuse origins.'),
        ('VRM_Request_Log.csv', 'Provenance', 'Append-only log of attempted live requests.'),
        ('Installation_ID.txt', 'Provenance', 'Installation identifier recorded for live acquisition.'),
    ]
    path = out / 'VRM_Output_Index.csv'
    temp = path.with_suffix('.csv.tmp')
    with temp.open('w', encoding='utf-8-sig', newline='') as handle:
        writer = csv.writer(handle)
        writer.writerow(['Path', 'Category', 'Present', 'Description'])
        for name, category, description in outputs:
            writer.writerow([name, category, (out / name).exists(), description])
    temp.replace(path)


# 6. Command-line configuration and workflow


def boundary_text(value):
    """Keep the original date format at UTC midnight; retain seconds elsewhere."""
    if value.time() == datetime.min.time():
        return value.date().isoformat()
    return value.strftime('%Y-%m-%dT%H:%M:%SZ')


def parse_time(text):
    value = datetime.fromisoformat(text.strip().replace('Z', '+00:00'))
    if value.microsecond:
        raise ValueError('Enter the time to whole seconds.')
    return value


def cli_boundary(text):
    value = parse_time(text)
    return (value if value.tzinfo else value.replace(tzinfo=UTC)).astimezone(UTC)


def local_boundary(value, zone):
    if value.tzinfo:
        return value.astimezone(UTC)
    # Round-trip both folds. A skipped spring time has no valid instant;
    # a repeated autumn time requires an explicit offset to disambiguate.
    candidates = set()
    for fold in (0, 1):
        wall = value.replace(fold=fold, tzinfo=zone)
        instant = wall.astimezone(UTC)
        if instant.astimezone(zone).replace(tzinfo=None) == value:
            candidates.add(instant)
    if len(candidates) != 1:
        raise ValueError('Skipped or repeated local time. Enter an explicit UTC offset.')
    return candidates.pop()


def interactive_period():
    try:
        zone = ZoneInfo('Europe/Vienna')
        label = 'Europe/Vienna'
    except ZoneInfoNotFoundError:
        # Windows Python may have no IANA database. Use system-local DST rules.
        zone = None
        label = 'computer local time'
    while True:
        print(f'Request period ({label})')
        print('  1  Custom date and time')
        print('  2  Number of days ago at 00:00 until now')
        print('  3  Number of calendar months ago at 00:00 until now')
        choice = input('Select 1, 2 or 3: ').strip()
        try:
            if choice == '1':
                start = local_boundary(parse_time(input('Start (YYYY-MM-DD HH:MM[:SS]): ')), zone)
                end = local_boundary(parse_time(input('End, exclusive (YYYY-MM-DD HH:MM[:SS]): ')), zone)
            elif choice in ('2', '3'):
                unit = 'days' if choice == '2' else 'months'
                count = int(input(f'Number of {unit}: '))
                if count < 1:
                    raise ValueError('Enter a positive whole number.')
                end = datetime.now(UTC).replace(microsecond=0)
                today = end.astimezone(zone).date()
                if choice == '2':
                    first = today - timedelta(days=count)
                else:
                    year, month = divmod(today.year*12 + today.month-1-count, 12)
                    month += 1
                    first = date(year, month, min(today.day, monthrange(year, month)[1]))
                start = local_boundary(datetime.combine(first, datetime.min.time()), zone)
            else:
                raise ValueError('Choose 1, 2 or 3.')
            if not start < end <= datetime.now(UTC):
                raise ValueError('Start must precede end, and end must be no later than now.')
            print(f'Requested UTC period: {boundary_text(start)} to {boundary_text(end)} (exclusive)')
            return start, end
        except (ValueError, OverflowError) as error:
            print(f'Invalid period: {error}')


def main():
    ap=argparse.ArgumentParser(description=__doc__,formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--start',type=cli_boundary,help='UTC start (date or ISO timestamp)')
    ap.add_argument('--end',type=cli_boundary,help='UTC end, exclusive (date or ISO timestamp)')
    ap.add_argument('--reference-start',type=cli_boundary,help='Optional shorter start for nonhistorical statistics; default: request full history')
    ap.add_argument('--interactive',action='store_true',help='Choose a custom period interactively; add --graph for native Graph data.')
    ap.add_argument('--thesis',action='store_true',help='V6 archive: statistics from 2025-08-01, component Graph from 2026-06-01, both through 2026-11-28 UTC. Uses VRM_API_Export_V6 beside this script.')
    ap.add_argument('--graph',action='store_true',help='Also acquire detailed Graph channels')
    ap.add_argument('--graph-start',type=cli_boundary,help='Graph start (implies --graph); default: end minus 184 days')
    ap.add_argument('--groups',nargs='+',choices=list(CATALOG),help='Override default group selection')
    ap.add_argument('--chunk-days',type=int,default=7)
    ap.add_argument('--delay',type=float,default=2)
    ap.add_argument('--reuse',nargs='+',default=[],help='Previous export ZIPs or extracted folders from the SAME installation')
    ap.add_argument('--offline',action='store_true',help='Consolidate existing raw responses only; no API requests')
    ap.add_argument('--output',type=Path,help='Existing/new output folder; existing raw requests are reused on resume')
    ap.add_argument('--list',action='store_true',help='Print available query groups and exit')
    args=ap.parse_args()
    if args.list:
        for g in CATALOG.values():
            print(f'{g.name:22} {g.kind:6} {g.interval:7} {g.instance:4} {" ".join(g.codes) or g.stat_type}')
        return
    args.thesis = args.thesis or len(sys.argv)==1
    if args.interactive and (args.thesis or args.start or args.end):
        ap.error('--interactive selects its own period. Omit --thesis, --start and --end.')
    if args.thesis:
        if args.groups or args.start or args.end or args.graph_start or args.reference_start:
            ap.error('--thesis fixes the groups and UTC periods. Omit it for a custom export.')
        args.start = cli_boundary('2025-08-01')
        args.graph_start = cli_boundary('2026-06-01')
        args.end = cli_boundary('2026-11-29')
        args.groups = [g.name for g in CATALOG.values() if
                       (g.kind == 'Stats' and g.name != 'LoadHourly') or g.name in THESIS_GRAPH]
        if args.output is None:
            args.output = Path(__file__).resolve().parent / 'VRM_API_Export_V6'
    elif args.interactive or (args.start is None and args.end is None and sys.stdin.isatty()):
        args.start, args.end = interactive_period()
        if args.graph_start is None and (args.graph or args.groups):
            args.graph_start = args.start
    else:
        args.start = args.start or cli_boundary('2025-08-01')
        args.end = args.end or cli_boundary(datetime.now(UTC).date().isoformat())
    if not args.start < args.end <= datetime.now(UTC):
        ap.error('Use a valid past UTC date range; end is exclusive.')
    if not 1<=args.chunk_days<=7 or args.delay<1:
        ap.error('chunk-days must be 1..7; delay must be >=1 second.')
    if args.groups:
        selected = [CATALOG[name] for name in args.groups]
    else:
        selected = [
            group for group in CATALOG.values()
            if (group.kind == 'Stats' and group.name != 'LoadHourly')
            or (group.kind == 'Graph' and (args.graph or args.graph_start))
        ]
    out=args.output or Path(__file__).resolve().parent/('VRM_API_Export_'+datetime.now().strftime('%Y%m%d_%H%M%S'))
    raw=out/'Raw_JSON'
    raw.mkdir(parents=True,exist_ok=True)
    # A previous success receipt must never validate an interrupted rebuild.
    receipt = out / THESIS_RECEIPT
    receipt.unlink(missing_ok=True)
    source_file=out/'VRM_Sources.json'
    sources=json.loads(source_file.read_text(encoding='utf-8')) if source_file.exists() else {}
    plan = None
    try:
        import_old(args.reuse,raw,sources)
        files=inventory(raw)
        coverage={}
        for g,a,b,f,err in files:
            if not err:
                coverage.setdefault(g.name,[]).append((a,b))
        plan=[]
        for g in selected:
            start=args.start
            if g.kind=='Graph':
                start=max(start,args.graph_start or (args.end-timedelta(days=184)))
            elif args.reference_start and not g.historical:
                start=max(start,args.reference_start)
            for a,b in uncovered(start,args.end,coverage.get(g.name,[])):
                while a<b:
                    end=min(b,a+timedelta(days=1 if g.kind=='Graph' else args.chunk_days))
                    # Keep internal statistics boundaries on the source grid.
                    if end < b and g.kind == 'Stats':
                        end = end.replace(minute=0 if g.interval=='hours' else (end.minute//15)*15,
                                          second=0, microsecond=0)
                    plan.append((g,a,end))
                    a=end
        write_pending(out, plan)
        with (out/'VRM_Query_Groups.csv').open('w',encoding='utf-8-sig',newline='') as h:
            w=csv.writer(h)
            w.writerow(['Group','Kind','Interval','Instance','ShowInstance','Type','Codes','Selected'])
            w.writerows((g.name,g.kind,g.interval,g.instance,g.grouped,g.stat_type,';'.join(g.codes),g in selected) for g in CATALOG.values())
        print(f'{len(files)} stored response files; {len(plan)} new request windows planned.',flush=True)
        if not args.offline:
            acquire(out,raw,sources,plan,args)
    finally:
        atomic_write(source_file,json.dumps(sources,indent=2,ensure_ascii=False).encode('utf-8'))
        native_days = export_tables(out,raw,sources,check_native=args.thesis)
        if plan is not None:
            remaining=[]
            for g,a,b in plan:
                f=raw/filename(g,a,b)
                try:
                    validate(decode(f.read_bytes()),g)
                except (OSError,ValueError,TypeError,KeyError):
                    remaining.append((g,a,b))
            write_pending(out, remaining)
            print(f'{len(remaining)} planned requests remain outstanding.')
        write_output_index(out)
        print('Results saved in:',out.resolve())
    if args.thesis:
        if remaining:
            raise ValueError(f'{len(remaining)} requests still pending. Inspect VRM_Pending_Requests.csv and resume with the same output.')
        first = utc_ms(args.graph_start) // 86400000
        last = utc_ms(args.end) // 86400000
        requested_days = set(range(first,last))
        for key in native_days:
            native_days[key] &= requested_days
        missing = [f'{g}/{c}' for (g,c),days in native_days.items() if not days]
        if missing:
            raise ValueError('No valid minute-spaced readings in the native period for ' + ', '.join(missing)
                             + '. Inspect VRM_Series_Audit.csv and the original Graph responses.')
        common = set.intersection(*native_days.values())
        if not common:
            raise ValueError('Required native channels have no common recording day in the requested period.')
        result = dict(Profile='V6-thesis', StatsStartUTC=boundary_text(args.start),
                      NativeStartUTC=boundary_text(args.graph_start), EndUTCExclusive=boundary_text(args.end),
                      RequestedNativeDays=len(requested_days), CommonNativeDays=len(common),
                      DaysByChannel={f'{g}/{c}':len(days) for (g,c),days in native_days.items()})
        atomic_write(receipt,(json.dumps(result,indent=2)+'\n').encode())
        write_output_index(out)
        print(f'V6 acquisition: all requests accounted for. Required channels had minute-spaced readings on '
              f'{len(common)}/{len(requested_days)} common UTC days. MATLAB checks exact timestamp overlap.')

if __name__=='__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit('Interrupted. Existing raw responses are preserved; resume with --output.')
    except Exception as exc:
        sys.exit(f'Error: {exc}')
