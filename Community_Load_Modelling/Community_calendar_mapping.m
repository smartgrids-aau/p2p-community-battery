function [SourceIndex, DailyAudit] = Community_calendar_mapping( ...
    SourceTime, TargetTime, localZone)
% Calendar mapping for annual neighbour profiles
% Purpose      Match source quarter-hours to the dates and local clock times of the
%              producer simulation.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (V6)
%
% Run          Called by Community_calendar_validation.m as [idx,audit] =
%              Community_calendar_mapping(sourceTime,targetTime,localZone).
% Input        One complete source-year UTC quarter-hour series and the continuous target
%              timestamps. The default local zone is Europe/Vienna.
% Output       SourceIndex selects rows of the original profile. DailyAudit records the
%              chosen source date and seasonal offset for each target date.
% Conventions  Select the nearest seasonal day with the same weekday and DST day length. On
%              ties, prefer a consecutive source date, then the earlier date.
% Quality      Check cadence, transition-day clock occurrences and complete source days.
%              Apply one common map to profiles with identical source timestamps.
% AI support   AI tools assisted with restructuring, documentation and verification.

%% 1. Validate input grids
if nargin < 3 || isempty(localZone), localZone = 'Europe/Vienna'; end
SourceTime = SourceTime(:);
TargetTime = TargetTime(:);
validateGrid(SourceTime,'Source');
validateGrid(TargetTime,'Target');
assert(ismember(numel(SourceTime),[35040 35136]), ...
    'Source must contain one complete annual 15-minute grid.');
SourceTime.TimeZone = 'UTC';
TargetTime.TimeZone = 'UTC';
sourceLocal = SourceTime; sourceLocal.TimeZone = localZone;
targetLocal = TargetTime; targetLocal.TimeZone = localZone;

%% 2. Identify source local days and their complete DST-aware grids
% Use UTC-tagged date labels solely as civil calendar dates (not instants).
sourceDate = civilDate(sourceLocal);
targetDate = civilDate(targetLocal);
[sd,~,sg] = unique(sourceDate,'sorted');
[td,~,tg] = unique(targetDate,'sorted');
sourceRows = accumarray(sg,(1:numel(sg))',[],@(x){sort(x)});
targetRows = accumarray(tg,(1:numel(tg))',[],@(x){sort(x)});
sourceCount = zeros(numel(sd),1);
complete = false(numel(sd),1);
for j = 1:numel(sd)
    expected = localDayGrid(sd(j),localZone);
    rows = sourceRows{j};
    sourceCount(j) = numel(expected);
    complete(j) = isequal(SourceTime(rows),expected);
end
assert(nnz(complete)>=360,'Too few complete local source days.');
sourceWeekday = weekday(sd);
sourceSeason = seasonDay(sd);

%% 3. Match each target day to a source day
SourceIndex = zeros(numel(TargetTime),1);
selected = zeros(numel(td),1);
seasonOffset = zeros(numel(td),1);
expectedCount = zeros(numel(td),1);
usedCount = zeros(numel(td),1);
for j = 1:numel(td)
    expected = localDayGrid(td(j),localZone);
    expectedCount(j) = numel(expected);
    rows = targetRows{j};
    usedCount(j) = numel(rows);
    % Position in the complete local day also identifies repeated fall hours.
    [ok,position] = ismember(TargetTime(rows),expected);
    assert(all(ok),'Target timestamps do not match a local day grid.');
    candidates = find(complete & sourceCount==expectedCount(j) & ...
        sourceWeekday==weekday(td(j)));
    assert(~isempty(candidates),'No compatible source day: %s',char(td(j)));
    % Circular seasonal distance; leap template retains February 29.
    delta = mod(sourceSeason(candidates)-seasonDay(td(j))+183,366)-183;
    score = abs(delta);
    best = find(score==min(score));
    % Prefer continuity on a tie; otherwise prefer earlier source date.
    if j>1 && numel(best)>1
        adjacent = sd(candidates(best))==sd(selected(j-1))+caldays(1);
        if any(adjacent), best = best(find(adjacent,1)); end
    end
    best = best(1);
    selected(j) = candidates(best);
    seasonOffset(j) = delta(best);
    srows = sourceRows{selected(j)};
    SourceIndex(rows) = srows(position);
end

%% 4. Invariant checks and mapping audit
assert(all(SourceIndex>=1 & SourceIndex<=numel(SourceTime)), ...
    'Source index out of bounds.');
matched = sourceLocal(SourceIndex);
assert(all(hour(matched)==hour(targetLocal) & ...
    minute(matched)==minute(targetLocal) & ...
    weekday(matched)==weekday(targetLocal)), ...
    'Local clock or weekday was not preserved.');
assert(all(tzoffset(matched)==tzoffset(targetLocal) | ...
    expectedCount(tg)==96), ...
    'DST occurrence mismatch on a transition day.');
sourceAdvance = [NaN; days(diff(sd(selected)))];
DailyAudit = table(td,sd(selected),weekday(td),seasonOffset, ...
    expectedCount,usedCount,sourceAdvance, ...
    'VariableNames',{'TargetDate','SourceDate','Weekday', ...
    'SeasonOffset_days','ExpectedIntervals','MappedIntervals', ...
    'SourceDayAdvance_days'});
end

%% Local helper functions
function validateGrid(t,name)
assert(isdatetime(t) && ~isempty(t) && ~isempty(t.TimeZone), ...
    '%s timestamps must be nonempty and timezone-aware.',name);
assert(all(~isnat(t)) && all(seconds(diff(t))==900), ...
    '%s grid must be strictly contiguous at 15-minute resolution.',name);
assert(all(mod(posixtime(t),900)==0), ...
    '%s grid must lie on UTC quarter-hour boundaries.',name);
end

function d = civilDate(t)
d = datetime(year(t),month(t),day(t),'TimeZone','UTC');
end

function g = localDayGrid(d,zone)
a = datetime(year(d),month(d),day(d),'TimeZone',zone);
b = a+caldays(1);
g = (a:minutes(15):b-minutes(15))';
g.TimeZone = 'UTC';
end

function n = seasonDay(d)
a = datetime(2000*ones(size(d)),month(d),day(d),'TimeZone','UTC');
n = days(a-datetime(2000,1,1,'TimeZone','UTC'));
end
