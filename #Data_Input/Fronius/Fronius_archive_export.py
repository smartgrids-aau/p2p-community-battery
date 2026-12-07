#!/usr/bin/env python3
"""Fronius AC-PV archive acquisition

Purpose      Export archived AC generation measurements from a Fronius inverter.
Thesis       Modelling and Sizing of Community Battery Storage for
             Peer-to-Peer Energy Sharing (Bachelor's thesis)
Author       Andreas Schriefl, University of Klagenfurt
Development  September–December 2026

Run          Python 3.9+ with XlsxWriter. Run without arguments for the period
             menu and inverter address prompt. Use --excel-only to rebuild Excel.
Input        Local inverter archive (Detail series) and cached raw JSON batches.
Output       Fronius_archive/Fronius_raw.csv is the MATLAB input. Also writes the
             Excel workbook, download report and requested-period record.
Conventions  Interactive input is local to the installation. Windows include the
             start and exclude the end. Legacy date-only --end includes that day.
             The inverter supplies calendar-day batches; CSV and Excel are filtered
             by sample timestamp. Energy (Wh), power (W) and duration (s) retain
             their native cadence. No interpolation or partial-sample scaling.
Quality      Missing channels remain empty. DST transition batches retain their
             review flags and original nominal timestamps for MATLAB.
AI support   AI tools assisted with restructuring, request-period selection,
             documentation and offline tests using synthetic archive responses.
API Manual   https://www.fronius.com/en/help-center/solar-energy/products/monitoring-control/solutions/open-interfaces/fronius-solar-api-json-
"""
import argparse
import calendar
import csv
import json
import time
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import urlencode
from urllib.request import urlopen

CHANNELS = ('EnergyReal_WAC_Sum_Produced', 'PowerReal_PAC_Sum', 'TimeSpanInSec')
FIELDS = ('timestamp_local_nominal', 'timestamp_utc', 'dst_review', 'device',
          'archive_start', 'offset_s', 'energy_Wh', 'power_W', 'duration_s')

UTC = timezone.utc


# 1. Request period and installation-local calendar
def parse_time(text):
    value = datetime.fromisoformat(text.strip().replace('Z', '+00:00'))
    if value.microsecond:
        raise ValueError('Enter the time to whole seconds.')
    return value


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


def installation_zone():
    try:
        return ZoneInfo('Europe/Vienna')
    except ZoneInfoNotFoundError:
        # Windows without IANA tzdata uses the computer's local DST rules.
        return None


def interactive_period(zone):
    label = 'Europe/Vienna' if zone else 'computer local time'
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
                    first = date(year, month, min(today.day, calendar.monthrange(year, month)[1]))
                start = local_boundary(datetime.combine(first, datetime.min.time()), zone)
            else:
                raise ValueError('Choose 1, 2 or 3.')
            if not start < end <= datetime.now(UTC):
                raise ValueError('Start must precede end, and end must be no later than now.')
            print(f'Requested UTC period: {start.isoformat()} to {end.isoformat()} (exclusive)')
            return start, end
        except (ValueError, OverflowError) as error:
            print(f'Invalid period: {error}')



def command_period(start, end, zone, now):
    # Date-only CLI bounds retain the inclusive end day of the original exporter.
    start = local_boundary(parse_time(start or '2025-08-01'), zone)
    if end is None:
        stop = now
    elif len(end.strip()) == 10:
        next_day = date.fromisoformat(end) + timedelta(days=1)
        stop = local_boundary(datetime.combine(next_day, datetime.min.time()), zone)
        if date.fromisoformat(end) == now.astimezone(zone).date():
            stop = now
    else:
        stop = local_boundary(parse_time(end), zone)
    if not start < stop <= now:
        raise ValueError('Choose an increasing period ending no later than now.')
    return start, stop


def selected_sample(row, start, end, zone):
    if row[1]:
        instant = datetime.fromisoformat(row[1])
    else:
        nominal = datetime.fromisoformat(row[0])
        # Preserve the reviewed local labels of a whole transition day. For
        # partial days MATLAB assigns a repeated autumn label to its first fold.
        day = nominal.date()
        midnight = datetime.combine(day, datetime.min.time())
        if start <= local_boundary(midnight, zone) and local_boundary(midnight + timedelta(days=1), zone) <= end:
            return True
        instant = nominal.replace(tzinfo=zone, fold=0).astimezone(UTC)
        if instant.astimezone(zone).replace(tzinfo=None) != nominal:
            return False
    return start <= instant < end


# 2. Archive batch planning, decoding and recovery
def transition_day(d):
    return d.month in (3, 10) and d.weekday() == 6 and d.day + 7 > calendar.monthrange(d.year, d.month)[1]

def batches(start, end):
    while start <= end:
        stop = min(end, start + timedelta(days=14))
        if transition_day(start):
            stop = start
        else:
            for n in range(1, (stop-start).days+1):
                if transition_day(start + timedelta(days=n)):
                    stop = start + timedelta(days=n-1)
                    break
        yield start, stop
        start = stop + timedelta(days=1)

def parse(payload, review, device_id):
    status = payload['Head']['Status']
    if status['Code'] != 0:
        raise ValueError(f'API error {status["Code"]}: {status.get("Reason", "")}')
    rows = []
    for device, node in payload['Body']['Data'].items():
        if device != f'inverter/{device_id}':
            continue
        data = node['Data']
        series = [{int(k): v for k, v in data.get(c, {}).get('Values', {}).items()} for c in CHANNELS]
        if not series[0] or not any(v is not None for v in series[0].values()):
            continue
        start = datetime.fromisoformat(node['Start'])
        for offset in sorted(set().union(*(s.keys() for s in series))):
            stamp = start + timedelta(seconds=offset)
            utc = '' if review else stamp.astimezone(timezone.utc).isoformat()
            rows.append((stamp.replace(tzinfo=None).isoformat(), utc, int(review),
                         device, node['Start'], offset, *(s.get(offset) for s in series)))
    if not rows:
        raise ValueError(f'No energy data for inverter/{device_id}')
    return rows

def retrieve(args, raw, start, end, mode):
    suffix = {'system':'', 'device':f'_device{args.device}',
              'energy':f'_device{args.device}_energy', 'system_energy':f'_system_energy'}[mode]
    path = raw / f'{start}_to_{end}{suffix}.json'
    # A cached response captured before its final local day ended is provisional.
    # Refresh it on subsequent runs so an earlier partial day cannot hide later rows.
    closed = datetime.combine(end + timedelta(days=1), datetime.min.time())
    if path.exists() and path.stat().st_mtime >= local_boundary(closed, args.zone).timestamp():
        try:
            return parse(json.loads(path.read_text(encoding='utf-8')), transition_day(start), args.device), 'cached ' + mode
        except (ValueError, KeyError, TypeError):
            pass
    query = [('Scope', 'Device' if mode in ('device','energy') else 'System'), ('SeriesType','Detail'),
             ('StartDate',str(start)), ('EndDate',str(end))]
    if mode in ('device','energy'):
        query += [('DeviceClass','Inverter'), ('DeviceId',str(args.device))]
    query += [('Channel', c) for c in (CHANNELS[:1] if mode in ('energy','system_energy') else CHANNELS)]
    url = f'http://{args.ip}/solar_api/v1/GetArchiveData.cgi?{urlencode(query)}'
    try:
        with urlopen(url, timeout=120) as response:
            content = response.read()
        rows = parse(json.loads(content), transition_day(start), args.device)
    except Exception:
        # Do not overwrite any previously saved JSON with a new error response.
        if 'content' in locals():
            path.with_suffix('.error.json').write_bytes(content)
        raise
    finally:
        time.sleep(0.5)
    path.write_bytes(content)
    return rows, mode

def recover(args, raw, start, end):
    # Reuse cached full-size batches before attempting any new requests.
    errors = []
    for mode in ('system','device') if start != end else ('system','device','energy','system_energy'):
        try:
            rows, source = retrieve(args, raw, start, end, mode)
            yield start, end, rows, source, ''
            return
        except Exception as exc:
            errors.append(f'{mode}: {exc}')
    if start < end:
        print(f'{start} to {end}: splitting failed batch ({errors[0]})', flush=True)
        mid = start + timedelta(days=(end-start).days // 2)
        yield from recover(args, raw, start, mid)
        yield from recover(args, raw, mid + timedelta(days=1), end)
    else:
        yield start, end, [], '', ' | '.join(errors)

# 3. Excel view of the canonical CSVs

def export_excel(csv_path, report_path, xlsx_path):
    """Export existing CSVs without changing or filling missing measurements."""
    import xlsxwriter

    tmp = xlsx_path.with_suffix('.tmp.xlsx')
    try:
        with xlsxwriter.Workbook(str(tmp), {
            'constant_memory': True,
            'strings_to_formulas': False,
            'strings_to_urls': False,
        }) as wb:
            header_fmt = wb.add_format({'bold': True, 'bg_color': '#203864', 'font_color': '#FFFFFF'})
            datetime_fmt = wb.add_format({'num_format': 'yyyy-mm-dd hh:mm:ss'})
            date_fmt = wb.add_format({'num_format': 'yyyy-mm-dd'})
            number_fmt = wb.add_format({'num_format': '0.000000'})

            def add_sheet(path, name, widths, date_cols, datetime_cols, integer_cols, number_cols):
                ws = wb.add_worksheet(name)
                ws.freeze_panes(1, 0)
                for col, width in enumerate(widths):
                    ws.set_column(col, col, width)
                with path.open('r', newline='', encoding='utf-8-sig') as f:
                    reader = csv.reader(f)
                    headers = next(reader)
                    ws.write_row(0, 0, headers, header_fmt)
                    row_idx = 0
                    for row_idx, row in enumerate(reader, 1):
                        if row_idx >= 1048576:
                            raise ValueError(f'{name} exceeds the Excel worksheet row limit.')
                        for col, value in enumerate(row):
                            if value == '':
                                continue  # Preserve missing values as empty cells.
                            if col in datetime_cols:
                                stamp = datetime.fromisoformat(value)
                                if stamp.tzinfo is not None:
                                    stamp = stamp.astimezone(timezone.utc).replace(tzinfo=None)
                                ws.write_datetime(row_idx, col, stamp, datetime_fmt)
                            elif col in date_cols:
                                ws.write_datetime(row_idx, col, datetime.fromisoformat(value), date_fmt)
                            elif col in integer_cols:
                                ws.write_number(row_idx, col, int(value))
                            elif col in number_cols:
                                ws.write_number(row_idx, col, float(value), number_fmt)
                            else:
                                ws.write_string(row_idx, col, value)
                    ws.autofilter(0, 0, row_idx, len(headers)-1)

            # UTC timestamps are stored as Excel date/time values in UTC;
            # Excel does not support timezone-aware cells. Archive offsets stay as text.
            add_sheet(csv_path, 'Raw data', [23, 23, 13, 16, 29, 13, 18, 18, 16],
                      set(), {0, 1}, {2, 5}, {6, 7, 8})
            if report_path.is_file():
                add_sheet(report_path, 'Download report', [14, 14, 12, 65, 20, 18, 18, 20],
                          {0, 1}, set(), {2, 5, 6, 7}, set())
            else:
                print(f'Excel export: {report_path.name} not found; exporting raw data only.')
        tmp.replace(xlsx_path)
    except Exception:
        tmp.unlink(missing_ok=True)
        raise
    print(f'Excel saved to {xlsx_path.resolve()}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ip', nargs='?', help='Inverter IP address (not needed with --excel-only)')
    parser.add_argument('--start', help='Local start date or ISO date/time (inclusive)')
    parser.add_argument('--end', help='Local end date (inclusive) or ISO date/time (exclusive)')
    parser.add_argument('--out', type=Path, default=Path('Fronius_archive'))
    parser.add_argument('--device', type=int, default=1)
    parser.add_argument('--excel-only', action='store_true', help='Convert existing CSV files to Excel without contacting the inverter')
    args = parser.parse_args()
    try:
        import xlsxwriter
    except ImportError:
        parser.error('Excel export requires XlsxWriter. Install it with: python -m pip install XlsxWriter')
    csv_path = args.out / 'Fronius_raw.csv'
    report_path = args.out / 'download_report.csv'
    xlsx_path = args.out / 'Fronius_raw.xlsx'
    if args.excel_only:
        if not csv_path.is_file():
            parser.error(f'Existing CSV not found: {csv_path}')
        export_excel(csv_path, report_path, xlsx_path)
        return
    args.zone = installation_zone()
    if args.start is None and args.end is None:
        period_start, period_end = interactive_period(args.zone)
    else:
        try:
            period_start, period_end = command_period(args.start, args.end, args.zone,
                                                      datetime.now(UTC).replace(microsecond=0))
        except (ValueError, OverflowError) as error:
            parser.error(str(error))
    first_day = period_start.astimezone(args.zone).date()
    last_day = (period_end - timedelta(seconds=1)).astimezone(args.zone).date()
    if not args.ip:
        args.ip = input('Fronius inverter IP address: ').strip()
    if not args.ip:
        parser.error('Enter the local inverter address.')

    raw = args.out / 'raw_json'
    raw.mkdir(parents=True, exist_ok=True)
    failures = []
    csv_tmp, report_tmp = csv_path.with_suffix('.csv.tmp'), report_path.with_suffix('.csv.tmp')
    with csv_tmp.open('w',newline='',encoding='utf-8') as f, report_tmp.open('w',newline='',encoding='utf-8') as report:
        writer, log = csv.writer(f), csv.writer(report)
        writer.writerow(FIELDS)
        log.writerow(['start','end','records','status','source','missing_energy','missing_power','missing_duration'])
        for start,end in batches(first_day,last_day):
            for a,b,rows,source,error in recover(args,raw,start,end):
                if not rows:
                    failures.append(str(a))
                    status = 'FAILED: ' + error
                else:
                    rows = [row for row in rows if selected_sample(row, period_start, period_end, args.zone)]
                    status = 'DST review' if transition_day(a) else 'OK'
                    if not rows:
                        status += '; no sample timestamps inside selected period'
                    if any(r[6] is None for r in rows):
                        status += '; missing energy values'
                    if any(r[7] is None or r[8] is None for r in rows):
                        status += '; partial channels'
                    writer.writerows(rows)
                log.writerow([a,b,len(rows),status,source,*(sum(r[i] is None for r in rows) for i in (6,7,8))])
                print(f'{a} to {b}: {len(rows)} records ({status}; {source})',flush=True)
                f.flush(); report.flush()
    # Preserve the v1 export once; publish completed new files only after the loop.
    import shutil
    for p in (csv_path, report_path):
        backup = p.with_suffix('.previous.csv')
        if p.exists() and not backup.exists():
            shutil.copy2(p, backup)
    csv_tmp.replace(csv_path)
    report_tmp.replace(report_path)
    export_excel(csv_path, report_path, xlsx_path)
    period_file = args.out / 'Fronius_Request_Period.csv'
    with period_file.open('w', newline='', encoding='utf-8') as handle:
        writer = csv.writer(handle)
        writer.writerow(['StartUTC', 'EndUTCExclusive', 'FirstArchiveDay', 'LastArchiveDay', 'Device'])
        writer.writerow([period_start.isoformat(), period_end.isoformat(), first_day, last_day, args.device])
    print(f'Files saved to {args.out.resolve()}')
    if failures:
        print('Unrecoverable dates in this run:', ', '.join(failures))
        raise SystemExit(1)

if __name__ == '__main__':
    main()
