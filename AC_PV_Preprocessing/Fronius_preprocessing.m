%% Fronius inverter archive preprocessing
% Purpose      Prepare quarter-hour AC-OUT PV generation from the Fronius Symo
%              archive and check the archive timestamp convention against VRM.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Place in AC_PV_Preprocessing and run the complete script.
%              Section 1 controls folder selection, the standalone timing
%              diagnostic, plotting and file export.
% Input        #Data_Input/Fronius/Fronius_archive/Fronius_raw.csv (inverter/1).
%              Fronius_Request_Period.csv records the request window if present.
%              The comparison reads VRM_API_preprocessed.mat or API15.csv
%              from VRM_Preprocessing/api_results.
% Output       ac_pv_results/Fronius_preprocessed.mat contains Fronius5 and
%              Fronius15 for AC_PV_synchronization.m. Fronius_Output_Index.csv
%              lists CSVs. Fronius_timestamp_comparison.png shows the monthly
%              and overall errors for both timestamp conventions.
%              thesis_results/Fronius_preprocessing.csv contains the quality
%              and gap figures for the selected archive output. timestampPairs
%              in the MAT file lets synchronization evaluate its own study dates.
% Conventions  The default archive label marks the interval end. Output
%              timestamps mark UTC interval starts. Archive energy is in Wh,
%              quarter-hour energy in kWh and mean AC power in W.
% Quality      Flag assumed night zeros, interpolation and allocations from
%              longer or overlapping records. A quarter-hour is complete only
%              when all three five-minute energy values are available.
% AI support   AI tools assisted with restructuring, documenting quality rules,
%              implementing the VRM timestamp comparison and thesis export,
%              and revising the plots.
%API Manual    https://www.fronius.com/en/help-center/solar-energy/products/monitoring-control/solutions/open-interfaces/fronius-solar-api-json-
clearvars; clc; close all;

%% 1. Configure the analysis and locate the archive
cfg.selectFilesAgain = false; % choose the archive folder; false uses the project input folder

localZone = 'Europe/Vienna';
cfg.compareTimestamps = true; % Diagnostic only; sampleLabel controls preprocessing.
cfg.vrmReferenceFile = ""; % Auto-find VRM_API_preprocessed.mat or API15.csv; or enter a full path.
cfg.comparisonStart = datetime(2025,10,1,'TimeZone',localZone); % standalone diagnostic only
cfg.comparisonEnd = cfg.comparisonStart + calyears(1); % exclusive, local midnight
automaticTimeRange = true; % false: use the manual local dates below
startLocal = datetime(2025,9,1,'TimeZone',localZone);
endLocal = datetime(2026,9,1,'TimeZone',localZone); % exclusive
sampleLabel = "end"; % archive label marks the end of the energy interval
maxGap_min = 30;     % 0: no interpolation; 180: provisional fill of the large gap
cfg.nightStartHour = 22; % local hour, inclusive
cfg.nightEndHour = 4;    % local hour, exclusive
longOverlapPolicy = "preferLong"; % "preferLong" or "unresolved"
makePlots = true;
writeFiles = true;
cfg.writeThesisResults = true;
cfg.thesisResultsFolder = 'thesis_results'; % relative to the project folder
writeExcel = false;  % Optional convenience workbook (MAT and CSV are canonical).
maxACPower_W = 4500; % nominal AC rating; review only, never clip
powerTolerance_W = 100; % review tolerance for measurement/rounding

scriptFolder = fileparts(mfilename('fullpath'));
assert(~isempty(scriptFolder),'Save the script before running it.');
projectFolder = fileparts(scriptFolder);
outFolder = fullfile(scriptFolder,'ac_pv_results');
inputFile = selectFroniusFile(projectFolder,cfg.selectFilesAgain);
if isempty(inputFile), fprintf('Fronius input selection cancelled.\n'); return; end
fprintf('Fronius archive: %s\n',inputFile);
assert(any(sampleLabel == ["start","end"]),'Invalid sampleLabel.');
assert(any(longOverlapPolicy == ["preferLong","unresolved"]),'Invalid overlap policy.');
assert(maxGap_min >= 0,'Invalid maximum gap duration.');
assert(all(ismember([cfg.nightStartHour,cfg.nightEndHour],0:23)),'Night window limits must be local hours from 0 to 23.');

%% 2. Import and timestamp normalization
opts = detectImportOptions(inputFile,'Delimiter',',','TextType','string');
textVars = {'timestamp_local_nominal','timestamp_utc','device','archive_start'};
numVars = {'dst_review','offset_s','energy_Wh','power_W','duration_s'};
assert(all(ismember([textVars numVars],opts.VariableNames)), ...
    'Select the original Fronius archive CSV (not a processed CSV). Required columns missing.');
opts = setvartype(opts,textVars,'string');
opts = setvartype(opts,numVars,'double');
raw = readtable(inputFile,opts);
assert(height(raw)>0 && all(raw.device=="inverter/1"),'Unexpected inverter or empty export.');
assert(all(ismember(raw.dst_review,[0 1])),'Invalid DST flags.');
fmt = 'yyyy-MM-dd''T''HH:mm:ss';
nominal = datetime(raw.timestamp_local_nominal,'InputFormat',fmt);
assert(~any(isnat(nominal)),'Unparseable nominal timestamps.');
assert(numel(unique(nominal))==height(raw),'Duplicate nominal timestamps: inspect before continuing.');

% First build a padded mapping grid. In auto mode use the source's local
% calendar days provisionally, then determine exact UTC coverage after mapping.
if automaticTimeRange
    startLocal = dateshift(min(nominal),'start','day'); startLocal.TimeZone = localZone;
    endLocal = dateshift(max(nominal),'start','day')+caldays(1); endLocal.TimeZone = localZone;
end
startUTC = startLocal; startUTC.TimeZone = 'UTC';
endUTC = endLocal; endUTC.TimeZone = 'UTC';
assert(endUTC>startUTC && mod(seconds(endUTC-startUTC),900)==0,'Invalid analysis period.');
assert(mod(posixtime(startUTC),900)==0,'Start must be on the UTC quarter-hour grid.');
gridStart = startUTC-hours(24);
gridEnd = endUTC+hours(24);
labelGrid = (gridStart:minutes(5):gridEnd)';
localGrid = labelGrid; localGrid.TimeZone = localZone;
localClock = localGrid; localClock.TimeZone = '';

% A fall-back day has two instances of 02:00..02:55. The archive has one.
% Map its labels to the first occurrence; the other is estimated only at night.
[uniqueClock,firstIndex] = unique(localClock,'stable');
rowUTC = NaT(height(raw),1,'TimeZone','UTC');
normal = raw.dst_review==0;
s = raw.timestamp_utc(normal);
assert(all(~ismissing(s) & (endsWith(s,'+00:00') | endsWith(s,'Z'))), ...
    'Non-DST UTC timestamps must use UTC offsets.');
rowUTC(normal) = datetime(extractBefore(s,20),'InputFormat',fmt,'TimeZone','UTC');
check = rowUTC(normal); check.TimeZone = localZone; check.TimeZone = '';
assert(all(check==nominal(normal)),'UTC and local timestamps disagree.');
review = ~normal;
[found,loc] = ismember(nominal(review),uniqueClock);
reviewRows = find(review);
rowUTC(reviewRows(found)) = labelGrid(firstIndex(loc(found)));
% A flagged timestamp within our padded period must have a valid local label.
inLocalRange = nominal >= min(localClock) & nominal <= max(localClock);
assert(~any(review & inLocalRange & isnat(rowUTC)),'Unmapped DST label in analysis period.');

% Internally, every grid slot represents [label-5 min,label) for end labels,
% or [label,label+5 min) for start labels. Output always uses interval starts.
if sampleLabel == "end"
    time5 = labelGrid-minutes(5);
else
    time5 = labelGrid;
end
% Determine actual source coverage; do not infer generation beyond the first
% and last archive records. In manual mode use the globally available normal
% UTC rows too, including those outside the padded mapping grid.
validLabels = rowUTC(~isnat(rowUTC));
assert(~isempty(validLabels),'No valid archive timestamps.');
coverageStart = min(validLabels); coverageEnd = max(validLabels)+minutes(5);
if sampleLabel == "end"
    coverageStart = coverageStart-minutes(5); coverageEnd = coverageEnd-minutes(5);
end
if automaticTimeRange
    % Keep partial edge quarters, flagged as incomplete rather than zero-filled.
    startUTC = datetime(floor(posixtime(coverageStart)/900)*900, ...
        'ConvertFrom','posixtime','TimeZone','UTC');
    endUTC = datetime(ceil(posixtime(coverageEnd)/900)*900, ...
        'ConvertFrom','posixtime','TimeZone','UTC');
    startLocal=startUTC; startLocal.TimeZone=localZone;
    endLocal=endUTC; endLocal.TimeZone=localZone;
end
fprintf('Output grid (UTC, end exclusive): %s to %s, %d intervals\n', ...
    char(string(startUTC)),char(string(endUTC)),seconds(endUTC-startUTC)/900);
[onGrid,idx] = ismember(rowUTC,labelGrid);
inside = ~isnat(rowUTC) & rowUTC>=gridStart & rowUTC<=gridEnd;
assert(~any(inside & ~onGrid),'Off-grid raw timestamps detected.');
assert(numel(unique(idx(onGrid)))==nnz(onGrid),'Duplicate UTC labels detected.');
N = numel(time5);
rawRow = zeros(N,1); rawRow(idx(onGrid)) = find(onGrid);
rawWh = nan(N,1); rawWh(idx(onGrid)) = raw.energy_Wh(onGrid);
duration = nan(N,1); duration(idx(onGrid)) = raw.duration_s(onGrid);
rawPower = nan(N,1); rawPower(idx(onGrid)) = raw.power_W(onGrid);
dstDays = unique(dateshift(nominal(review),'start','day'));
dstFlag = ismember(dateshift(localClock,'start','day'),dstDays);
% Includes the unreported repeated autumn hour, not just existing raw rows.

%% 3. Measurement quality and duration-aware energy allocation
% Quality codes: 0=unresolved, 1=direct, 2=long-record allocation,
% 3=estimated night zero, 4=linear estimate, 5=long-record overlap estimate.
% Regular 297/298/302/303 s measurements retain their nominal 5-min bins.
% Duration jitter does not warrant artificial second-level gaps/overlaps.
% Never replace a missing energy value with power=0 (not independent evidence).
valid = isfinite(rawWh) & rawWh>=0;
energy = rawWh; energy(~valid) = NaN;
quality = zeros(N,1,'uint8'); quality(valid) = 1;
conflict = false(N,1);
removedWh = zeros(N,1); % finite overlapping records excluded from working profile
longRows = find(valid & isfinite(duration) & duration>=450);
longAudit = table(NaT(0,1,'TimeZone','UTC'),zeros(0,1),zeros(0,1), ...
    zeros(0,1),zeros(0,1),zeros(0,1),strings(0,1), ...
    'VariableNames',{'LabelUTC','Duration_s','Energy_Wh','NominalSlots','OverlapRecords','Excluded_Wh','Action'});
for j = 1:numel(longRows)
    k = longRows(j);
    % Round the measured duration to the nearest nominal archive interval.
    % Assumes uniform power within the longer record; preserves its energy.
    n = round(duration(k)/300);
    if sampleLabel == "end", ids = (k-n+1:k)'; else, ids = (k:k+n-1)'; end
    if any(ids<1 | ids>N), error('Long interval crosses padded grid.'); end
    other = ids(ids~=k);
    overlap = other(valid(other));
    hasConflict = ~isempty(overlap) || any(quality(ids)==2 | quality(ids)==5);
    if any(quality(ids)==2 | quality(ids)==5)
        error('Multiple long records overlap: manual review required.');
    end
    excluded = 0;
    if hasConflict
        conflict(ids) = true;
        if longOverlapPolicy == "unresolved"
            energy(ids) = NaN; quality(ids) = 0;
            action = "Unresolved overlap";
        else
            % Explicit working assumption: long record supersedes shorter ones.
            % Keep excluded values in rawWh and document all removed energy.
            removedWh(overlap) = rawWh(overlap);
            excluded = sum(removedWh(overlap));
            energy(ids) = rawWh(k)/n; quality(ids) = 5;
            action = "Prefer long record; review";
        end
    else
        energy(ids) = rawWh(k)/n; quality(ids) = 2;
        action = "Distributed across nominal slots";
    end
    longAudit(end+1,:) = {labelGrid(k),duration(k),rawWh(k),n,numel(overlap),excluded,action};
end

%% 4. Gap handling (all estimates are flagged)
% Conservative night window for this installation in Austria. This also covers
% the repeated autumn DST hour. Night zero is an assumption, not measured data.
localStart5 = time5; localStart5.TimeZone = localZone;
clockHour = hour(localStart5)+minute(localStart5)/60;
night = mod(clockHour-cfg.nightStartHour,24)<mod(cfg.nightEndHour-cfg.nightStartHour,24);
withinCoverage = time5>=coverageStart & time5<coverageEnd;
nightFill = ~isfinite(energy) & night & ~conflict & withinCoverage;
energy(nightFill) = 0; quality(nightFill) = 3;

% Fill bounded gaps up to maxGap_min with a linear energy-rate approximation.
% Do not fill unresolved overlapping records or extrapolate outside the data.
% A 125-minute September gap is intentionally left unresolved by default.
missing = ~isfinite(energy);
edge = diff([false;missing;false]);
gapStart = find(edge==1); gapEnd = find(edge==-1)-1;
for j = 1:numel(gapStart)
    a = gapStart(j); b = gapEnd(j);
    if a>1 && b<N && (b-a+1)*5<=maxGap_min && ~any(conflict(a:b)) ...
            && all(withinCoverage(a:b)) ...
            && isfinite(energy(a-1)) && isfinite(energy(b+1))
        y = linspace(energy(a-1),energy(b+1),b-a+3)';
        energy(a:b) = y(2:end-1); quality(a:b) = 4;
    end
end

%% 5. Continuous 5-minute and 15-minute datasets
inPeriod = time5>=startUTC & time5<endUTC;
assert(nnz(inPeriod)==seconds(endUTC-startUTC)/300,'Incomplete time axis.');
Time = time5(inPeriod);
E = energy(inPeriod); Q = quality(inPeriod);
rawIndex = rawRow(inPeriod);
Fronius5 = table(Time,rawIndex,rawWh(inPeriod),rawPower(inPeriod),duration(inPeriod), ...
    E/1000,E*12,Q,dstFlag(inPeriod),conflict(inPeriod),removedWh(inPeriod)/1000, ...
    'VariableNames',{'Time','RawRow','RawEnergy_Wh','RawPower_W','Duration_s', ...
    'pv_fronius_kWh','pv_fronius_W','Quality','DSTReview','OverlapReview','ExcludedRaw_kWh'});

% Aggregate by contiguous physical UTC intervals, not by naive local time.
% A quarter with any unresolved input is NaN, never a partial energy total.
e5 = reshape(E,3,[]); q5 = reshape(Q,3,[]);
e15 = sum(e5,1)'/1000;
validCount = sum(isfinite(e5),1)';
e15(validCount<3) = NaN;
Time = Fronius5.Time(1:3:end);
Fronius15 = table(Time,e15,e15*4000,validCount, ...
    sum(q5==1,1)',any(q5==2 | q5==5,1)',any(q5==3 | q5==4,1)', ...
    any(q5==0,1)',any(reshape(Fronius5.DSTReview,3,[]),1)', ...
    any(reshape(Fronius5.OverlapReview,3,[]),1)', ...
    'VariableNames',{'Time','pv_fronius_kWh','pv_fronius_W','Valid5minCount', ...
    'Direct5minCount','Redistributed','Imputed','Unresolved','DSTReview','OverlapReview'});
Fronius15.Complete = ~Fronius15.Unresolved; % numeric completeness, not validated accuracy
assert(all(seconds(diff(Fronius15.Time))==900),'Nonuniform 15-minute grid.');
assert(all(E(isfinite(E))>=0),'Negative processed generation.');
% Supplemental review flags; do not change the V3 numerical treatment.
Fronius5.DurationReview = Fronius5.RawRow>0 & ...
    (~isfinite(Fronius5.Duration_s) | Fronius5.Duration_s<270 | Fronius5.Duration_s>330);
Fronius5.PowerReview = Fronius5.pv_fronius_W>maxACPower_W+powerTolerance_W;
Fronius15.DurationReview = any(reshape(Fronius5.DurationReview,3,[]),1)';
Fronius15.PowerReview = any(reshape(Fronius5.PowerReview,3,[]),1)' | ...
    Fronius15.pv_fronius_W>maxACPower_W+powerTolerance_W;
Fronius15.Review = Fronius15.DSTReview | Fronius15.OverlapReview | ...
    Fronius15.DurationReview | Fronius15.PowerReview | Fronius15.Imputed | Fronius15.Redistributed;

complete5 = repelem(~Fronius15.Unresolved,3);
assert(abs(sum(E(complete5))/1000-sum(e15,'omitnan'))<1e-8, ...
    'Energy mismatch in 5-to-15-minute aggregation.');

%% 6. Quality report and energy accounting
% All energies refer to the selected interval-start window. An end-labelled
% 00:00 raw record belongs to the previous day, not the following day.
qNames = ["Unresolved";"Direct";"Long allocation";"Night zero";"Linear estimate";"Overlap allocation"];
counts = arrayfun(@(k) nnz(Q==k),(0:5)');
qEnergy = arrayfun(@(k) sum(E(Q==k),'omitnan')/1000,(0:5)');
qualityReport = table((0:5)',qNames,counts,qEnergy, ...
    'VariableNames',{'Code','Description','Intervals5min','Energy_kWh'});
missingGrid = ~isfinite(E);
edge = diff([false;missingGrid;false]);
a = find(edge==1); b = find(edge==-1)-1;
gapReport = table(Fronius5.Time(a),Fronius5.Time(b)+minutes(5),(b-a+1)*5, ...
    'VariableNames',{'StartUTC','EndUTC','MissingMinutes'});
gapReport.StartLocal = gapReport.StartUTC; gapReport.StartLocal.TimeZone = localZone;
gapReport.EndLocal = gapReport.EndUTC; gapReport.EndLocal.TimeZone = localZone;
rawTotal = sum(Fronius5.RawEnergy_Wh,'omitnan')/1000;
knownTotal = sum(E,'omitnan')/1000;
excludedTotal = sum(Fronius5.ExcludedRaw_kWh);
imputedTotal = sum(E(Q==3 | Q==4),'omitnan')/1000;
partialQuarterEnergy = sum(E(~complete5),'omitnan')/1000;
% Includes redistribution crossing the analysis boundary and unresolved overlaps.
balanceResidual = knownTotal-(rawTotal-excludedTotal+imputedTotal);
settings = struct('version','V4','connection','AC-OUT','intervalMinutes',15, ...
    'timeConvention','UTC interval start','inputFile',inputFile,'localZone',localZone, ...
    'automaticTimeRange',automaticTimeRange,'startUTC',startUTC,'endUTC',endUTC, ...
    'coverageStartUTC',coverageStart,'coverageEndUTC',coverageEnd,'startLocal',startLocal, ...
    'endLocal',endLocal,'sampleLabel',sampleLabel,'maxGap_min',maxGap_min, ...
    'longOverlapPolicy',longOverlapPolicy,'maxACPower_W',maxACPower_W, ...
    'powerTolerance_W',powerTolerance_W, ...
    'missingPolicy','Unresolved quarters remain NaN; estimates retain quality flags');
% The exporter selects timestamps. An end-labelled 12:00 sample represents
% 11:55--12:00; the requested label window and physical coverage can differ.
% Store the sidecar separately so it never rounds or truncates measured energy.
requestPeriod = table();
periodFile = fullfile(fileparts(inputFile),'Fronius_Request_Period.csv');
if isfile(periodFile)
    periodOpts = detectImportOptions(periodFile,'Delimiter',',','TextType','string');
    required = {'StartUTC','EndUTCExclusive','FirstArchiveDay','LastArchiveDay','Device'};
    assert(all(ismember(required,periodOpts.VariableNames)), ...
        'Unexpected request-period columns in %s.',periodFile);
    periodOpts = setvartype(periodOpts,required,'string');
    requestPeriod = readtable(periodFile,periodOpts);
end
metadata = settings;
summary = table(height(raw),nnz(inPeriod),height(Fronius15),nnz(Fronius15.Unresolved), ...
    nnz(Fronius15.Imputed),nnz(Fronius15.OverlapReview),rawTotal,knownTotal, ...
    excludedTotal,imputedTotal,partialQuarterEnergy,balanceResidual, ...
    'VariableNames',{'RawRowsFile','Expected5min','Expected15min','Unresolved15min', ...
    'Imputed15min','OverlapReview15min','Raw_kWh','ProcessedKnown_kWh','ExcludedOverlap_kWh', ...
    'Imputed_kWh','KnownEnergyInIncompleteQuarters_kWh','AccountingResidual_kWh'});
summary.DurationReview15min = nnz(Fronius15.DurationReview);
summary.PowerReview15min = nnz(Fronius15.PowerReview);
summary.CompleteQuarterEnergy_kWh = sum(e15,'omitnan');
summary.Complete_pct = 100*mean(Fronius15.Complete);
SourceAudit = table(string(inputFile),height(raw),nnz(~isnat(rowUTC)), ...
    nnz(isnat(rowUTC)),nnz(~isfinite(raw.energy_Wh)),nnz(raw.energy_Wh<0), ...
    nnz(review),nnz(raw.duration_s>=450),sum(raw.energy_Wh,'omitnan')/1000, ...
    'VariableNames',{'File','RawRows','MappedRows','UnmappedRows','MissingEnergyRows', ...
    'NegativeEnergyRows','DSTReviewRows','LongRecords','RawEnergy_kWh'});
% Report complete quarters separately from partial 5-min energy. Local calendar
% boundaries account for DST; no assumption of 96 quarters on every day.
Daily = periodReport(Fronius15,Fronius5,localZone,'day');
Monthly = periodReport(Fronius15,Fronius5,localZone,'month');
disp(SourceAudit);
disp(summary); disp(qualityReport); disp(longAudit); disp(gapReport); disp(Monthly);
fprintf('Complete 15-minute intervals: %d / %d (%.4f%%)\n', ...
    nnz(~Fronius15.Unresolved),height(Fronius15),100*mean(~Fronius15.Unresolved));
if any(Fronius15.Unresolved)
    warning('Unresolved quarters remain. Resolve or explicitly exclude these quarters before simulation.');
end
if any(Fronius15.OverlapReview)
    warning('Long-record overlap treatment is provisional; inspect long_interval_report.');
end

% Compare raw archive labels before any estimated or redistributed energies.
% Both interpretations must be evaluated on exactly the same quarter-hours.
timestampComparison = table('Size',[0 4],'VariableTypes',{'string','double','double','double'}, ...
    'VariableNames',{'Period','PairedQuarters','StartLabelMAE_Wh','EndLabelMAE_Wh'});
timestampPairs = table(); % no columns means the optional VRM comparison was unavailable
if cfg.compareTimestamps
    vrmFile = cfg.vrmReferenceFile;
    if strlength(vrmFile)==0
        vrmFolder = fullfile(projectFolder,'VRM_Preprocessing','api_results');
        vrmFile = fullfile(vrmFolder,'VRM_API_preprocessed.mat');
        if ~isfile(vrmFile), vrmFile = fullfile(vrmFolder,'API15.csv'); end
    end
    try
        assert(isfile(vrmFile), ...
            'Run VRM_API_preprocessing.m first, or set cfg.vrmReferenceFile to VRM_API_preprocessed.mat or API15.csv.');
        fprintf('Fronius timestamp comparison with %s\n',vrmFile);
        timestampPairs = compareTimestamps(vrmFile,labelGrid,rawWh,duration,dstFlag,Fronius15.Time);
        inDiagnostic = timestampPairs.Time>=cfg.comparisonStart & timestampPairs.Time<cfg.comparisonEnd;
        if any(inDiagnostic)
            timestampComparison = summarizeTiming(timestampPairs(inDiagnostic,:),localZone);
            disp(timestampComparison);
        else
            warning('Fronius:EmptyTimingPeriod','No eligible pairs in the standalone diagnostic period.');
        end
    catch ME
        warning('Fronius:TimestampComparisonSkipped', ...
            'Fronius timestamp plot skipped. %s',ME.message);
    end
end
ThesisMetrics = archiveMetrics(qualityReport,gapReport,settings,cfg);
disp(ThesisMetrics(:,{'Key','Display','Unit','Context'}));

%% 7. Diagnostic plots
if makePlots
    local15 = Fronius15.Time; local15.TimeZone = localZone;
    local5 = Fronius5.Time; local5.TimeZone = localZone;
    day = dateshift(local5,'start','day');
    [G,days] = findgroups(day);
    dailyKnown = splitapply(@(v) sum(v,'omitnan')/1000,E,G);
    dailyMissing = splitapply(@(v) nnz(~isfinite(v)),E,G);
    plotFigures = froniusFigure('Fronius preprocessing overview');
    panels = tiledlayout(2,2,'TileSpacing','compact','Padding','compact');
    title(panels,'Fronius Symo: AC generation and data quality');
    nexttile; plot(local15,Fronius15.pv_fronius_W/1000); grid on;
    ylabel('Average AC power [kW]'); title('15-minute generation');
    nexttile; h1=bar(days,dailyKnown); hold on;
    dailyGridCount=splitapply(@numel,E,G);
    incompleteDay=dailyMissing>0 | dailyGridCount~=seconds((days+caldays(1))-days)/300;
    if any(incompleteDay)
        h2=plot(days(incompleteDay),dailyKnown(incompleteDay),'rx','MarkerSize',8);
        legend([h1 h2],{'Known generation','Incomplete day'},'Location','best');
    else
        legend(h1,'Known generation','Location','best');
    end
    grid on; ylabel('Known energy [kWh/day]'); title('Daily generation');
    nexttile; bar(1:numel(counts),counts); xticks(1:numel(counts)); xticklabels(qNames); xtickangle(20); ylim([0 max(1,max(counts)*1.12)]);
    ylabel('5-minute intervals'); title('Quality classifications (linear scale)'); grid on;
    for k=1:numel(counts), text(k,counts(k),sprintf('%d',counts(k)), ...
        'HorizontalAlignment','center','VerticalAlignment','bottom'); end
    nexttile; stairs(local15,cumsum(fillmissing(e15,'constant',0))); grid on;
    ylabel('Known complete-quarter energy [kWh]'); title('Cumulative energy (excludes gaps)');

    plotFigures(end+1) = froniusFigure('Fronius monthly generation');
    bar(Monthly.PeriodStartLocal,Monthly.KnownEnergy_kWh); grid on; hold on;
    partial=~Monthly.FullPeriod;
    if any(partial)
        plot(Monthly.PeriodStartLocal(partial),Monthly.KnownEnergy_kWh(partial),'rx','MarkerSize',8);
    end
    ylabel('Known energy [kWh/month]'); title('Monthly AC-OUT PV generation (red x: incomplete month)');

    if ~isempty(timestampComparison)
        T = timestampComparison;
        plotFigures(end+1) = froniusFigure('Fronius timestamp comparison');
        nMonths = height(T)-1;
        x = [1:nMonths, nMonths+2];
        bars = bar(x,[T.StartLabelMAE_Wh,T.EndLabelMAE_Wh],'grouped');
        bars(1).FaceColor = [0.32 0.44 0.58];
        bars(2).FaceColor = [0.02 0.50 0.43];
        xticks(x); xticklabels(T.Period); xtickangle(35);
        ylabel('Mean absolute difference per quarter-hour [Wh]');
        title('Fronius archive timestamps compared with VRM');
        subtitle(sprintf('%d paired quarter-hours | Overall mean absolute difference: start %.2f Wh, end %.2f Wh', ...
            T.PairedQuarters(end),T.StartLabelMAE_Wh(end),T.EndLabelMAE_Wh(end)));
        legend(bars,{'Interval start','Interval end'}, ...
            'Location','southoutside','Orientation','horizontal','Box','off');
        set(gca,'YGrid','on','Box','off');
    end

    % Plot the largest raw missing block in the requested period, even if filled.
    rawMissing = ~isfinite(Fronius5.RawEnergy_Wh);
    z = diff([false;rawMissing;false]); aa=find(z==1); bb=find(z==-1)-1;
    if ~isempty(aa)
        [~,j] = max(bb-aa); lo=max(1,aa(j)-12); hi=min(height(Fronius5),bb(j)+12);
        ix=lo:hi;
        plotFigures(end+1) = froniusFigure('Fronius largest raw gap');
        plot(local5(ix),Fronius5.RawEnergy_Wh(ix)*12/1000,'o-'); hold on;
        plot(local5(ix),Fronius5.pv_fronius_W(ix)/1000,'.-'); grid on;
        ylabel('Nominal average power [kW]'); xlabel('Local interval start');
        legend('Raw nominal energy','Processed energy','Location','best');
        title('Largest raw missing block: measured vs processed');
    end
end

%% 8. Export
if writeFiles
    if ~isfolder(outFolder), mkdir(outFolder); end
    % One catalogue keeps MAT variables, CSV names and workbook sheets aligned.
    reports = {
        'Fronius_15min.csv', 'Fronius15', '15min', 'Simulation inputs', Fronius15;
        'Fronius_5min.csv', 'Fronius5', '5min', 'Native grid', Fronius5;
        'Fronius_Summary.csv', 'summary', 'Summary', 'Energy accounting', summary;
        'Fronius_Quality.csv', 'qualityReport', 'Quality', 'Quality codes', qualityReport;
        'Fronius_Unresolved.csv', 'gapReport', 'Unresolved gaps', 'Missing intervals', gapReport;
        'Fronius_LongIntervals.csv', 'longAudit', 'Long intervals', 'Redistribution', longAudit;
        'Fronius_SourceAudit.csv', 'SourceAudit', 'Source audit', 'Input provenance', SourceAudit;
        'Fronius_Daily.csv', 'Daily', 'Daily', 'Calendar coverage', Daily;
        'Fronius_Monthly.csv', 'Monthly', 'Monthly', 'Calendar coverage', Monthly;
        'Fronius_timestamp_comparison.csv', 'timestampComparison', 'Timestamp comparison', 'VRM timing validation', timestampComparison;
        'Fronius_ThesisMetrics.csv', 'ThesisMetrics', 'Thesis metrics', 'Archive preprocessing results', ThesisMetrics;
    };
    if width(timestampPairs)>0
        reports(end+1,:)={'Fronius_timestamp_pairs.csv','timestampPairs','Timing pairs','Quarter-hour absolute differences',timestampPairs};
    end
    OutputIndex = cell2table(reports(:,1:4), ...
        'VariableNames',{'File','MATVariable','ExcelSheet','Category'});
    OutputIndex.Rows = cellfun(@height,reports(:,5));
    save(fullfile(outFolder,'Fronius_preprocessed.mat'),'Fronius5','Fronius15', ...
        'qualityReport','gapReport','longAudit','summary','settings','metadata','cfg', ...
        'Daily','Monthly','SourceAudit','raw','requestPeriod','OutputIndex','timestampComparison','timestampPairs','ThesisMetrics','-v7');
    for j = 1:size(reports,1)
        T = reports{j,5};
        for k = 1:width(T)
            v = T.Properties.VariableNames{k};
            if isdatetime(T.(v))
                if strcmp(v,'Time')
                    T.(v).Format = 'yyyy-MM-dd''T''HH:mm:ss''Z''';
                else
                    T.(v).Format = 'yyyy-MM-dd''T''HH:mm:ssXXX';
                end
            end
        end
        writetable(T,fullfile(outFolder,reports{j,1}));
    end
    writetable(OutputIndex,fullfile(outFolder,'Fronius_Output_Index.csv'));
    % Additional Excel export: same data and reports, no recalculation.
    if writeExcel
        excelFile = fullfile(outFolder,'Fronius_preprocessed.xlsx');
        excelTemp = [tempname(outFolder) '.xlsx'];
        try
            for j = 1:size(reports,1)
                T = reports{j,5};
                % Excel cannot store time zones. Keep UTC wall-clock values for
                % the simulation tables and explicitly labelled local times in the gap report.
                if j<=2
                    T.Properties.VariableNames{strcmp(T.Properties.VariableNames,'Time')} = 'TimeUTC';
                end
                for k = 1:width(T)
                    v = T.Properties.VariableNames{k};
                    if isdatetime(T.(v))
                        t = T.(v);
                        t.TimeZone = '';
                        t.Format = 'yyyy-MM-dd HH:mm:ss';
                        T.(v) = t;
                    end
                end
                writetable(T,excelTemp,'Sheet',reports{j,3});
            end
            [ok,msg] = movefile(excelTemp,excelFile,'f');
            assert(ok,'Cannot replace Excel workbook: %s',msg);
        catch ME
            if isfile(excelTemp), delete(excelTemp); end
            rethrow(ME);
        end
        fprintf('Excel workbook saved to %s\n',excelFile);
    end
    if makePlots
        for k = 1:numel(plotFigures)
            fig = plotFigures(k);
            set(findall(fig,'Type','legend'),'FontSize',9);
            stem = regexprep(fig.Name,'[^a-zA-Z0-9]+','_');
            drawnow;
            savefig(fig,fullfile(outFolder,[stem '.fig']));
            exportgraphics(fig,fullfile(outFolder,[stem '.png']),'Resolution',200);
            if strcmp(stem,'Fronius_timestamp_comparison')
                fprintf('Timestamp plot saved to %s\n',fullfile(outFolder,[stem '.png']));
            end
        end
    end
    fprintf('Results saved to %s\n',outFolder);
    if cfg.writeThesisResults
        publishThesisResults(ThesisMetrics,fullfile(projectFolder,cfg.thesisResultsFolder));
    end
end

%% Local functions
function T = compareTimestamps(file,labels,rawWh,duration,dstReview,quarterGrid)
% API15 contains quarter-hour UTC interval starts and a device-specific energy
% channel. Use only positive, returned energy without the VRM power-review flag.
columns = {'Time','vrm_pv_fronius_raw_kWh','vrm_pv_fronius_QualityCode','vrm_pv_fronius_PowerReview'};
[~,~,extension] = fileparts(file);
if strcmpi(extension,'.mat')
    ref = load(file,'API15');
    assert(isfield(ref,'API15') && istable(ref.API15),'The MAT file must contain the API15 table.');
    assert(all(ismember(columns,ref.API15.Properties.VariableNames)),'API15 lacks the Fronius energy or quality channels.');
    V = ref.API15(:,columns);
elseif strcmpi(extension,'.csv')
    opts = detectImportOptions(file,'Delimiter',',');
    assert(all(ismember(columns,opts.VariableNames)),'The CSV lacks the API15 Fronius energy or quality channels.');
    opts.SelectedVariableNames = columns;
    opts = setvartype(opts,'Time','string');
    opts = setvartype(opts,columns(2:end),'double');
    V = readtable(file,opts);
    V.Time = datetime(V.Time,'InputFormat',"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",'TimeZone','UTC');
else
    error('Select the VRM MAT file or API15.csv.');
end
assert(isdatetime(V.Time) && ~isempty(V.Time.TimeZone),'API15 timestamps must include a time zone.');
V.Time.TimeZone='UTC'; % the exported pair table uses UTC interval starts
assert(all(~isnat(V.Time)) && numel(unique(V.Time))==height(V),'API15 contains invalid or duplicate timestamps.');
inArchive = ismember(V.Time,quarterGrid);
valid = isfinite(V.vrm_pv_fronius_raw_kWh) & V.vrm_pv_fronius_raw_kWh>0 & ...
    V.vrm_pv_fronius_QualityCode==1 & V.vrm_pv_fronius_PowerReview==0;
V = V(inArchive & valid,:);

% For a quarter beginning at t, the start interpretation uses t, t+5, t+10;
% the end interpretation uses t+5, t+10, t+15. Require all four original
% labels to be regular and omit archive days flagged for DST timestamp review.
[found,first] = ismember(V.Time,labels);
assert(all(found & first+3<=numel(labels)),'Reference timestamps outside the padded five-minute grid.');
indices = first + (0:3);
regular = isfinite(rawWh) & rawWh>=0 & duration>=270 & duration<=330 & ~dstReview;
paired = all(reshape(regular(indices),size(indices)),2);
values = reshape(rawWh(indices(paired,:)),nnz(paired),4);
referenceWh = 1000*V.vrm_pv_fronius_raw_kWh(paired);
startError = abs(sum(values(:,1:3),2)-referenceWh);
endError = abs(sum(values(:,2:4),2)-referenceWh);
T = table(V.Time(paired),startError,endError,'VariableNames',{'Time','StartAbsError_Wh','EndAbsError_Wh'});
end

function T = summarizeTiming(pairs,zone)
localTime = pairs.Time; localTime.TimeZone = zone;
startError = pairs.StartAbsError_Wh; endError = pairs.EndAbsError_Wh;
[group,months] = findgroups(dateshift(localTime,'start','month'));
months.Format = 'yyyy-MM';
% The overall row weights each paired quarter equally across all months.
T = table([string(months);"Overall"],[splitapply(@numel,startError,group);numel(startError)], ...
    [splitapply(@mean,startError,group);mean(startError)], ...
    [splitapply(@mean,endError,group);mean(endError)], ...
    'VariableNames',{'Period','PairedQuarters','StartLabelMAE_Wh','EndLabelMAE_Wh'});
end

function fig = froniusFigure(name)
fig = figure('Name',name,'Color','w','Units','pixels','Position',[40 40 1600 900]);
end

function inputFile=selectFroniusFile(projectFolder,chooseFolder)
root=fullfile(projectFolder,'#Data_Input','Fronius');
folder=fullfile(root,'Fronius_archive');
if ~isfolder(folder), folder=root; end
desktop=usejava('desktop');
if desktop && (chooseFolder || ~isfolder(folder))
    startFolder=folder;
    if ~isfolder(startFolder), startFolder=projectFolder; end
    folder=uigetdir(startFolder,'Select the Fronius archive folder');
    if isequal(folder,0), inputFile=''; return; end
end
inputFile=fullfile(folder,'Fronius_raw.csv');
if isfile(inputFile), return; end
nestedFile=fullfile(folder,'Fronius_archive','Fronius_raw.csv');
if isfile(nestedFile), inputFile=nestedFile; return; end
if ~desktop, error('Expected the Fronius archive at %s.',inputFile); end
[name,folder]=uigetfile('*.csv','Select the complete Fronius archive CSV',fullfile(folder,'*.csv'));
if isequal(name,0), inputFile=''; return; end
inputFile=fullfile(folder,name);
end

function T=archiveMetrics(quality,gaps,settings,cfg)
    T=table('Size',[0 5],'VariableTypes',{'string','double','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context'});
    keys=["Unresolved","Direct","Long","NightZero","Linear","Overlap"];
    total=sum(quality.Intervals5min);
    for k=1:height(quality)
        add(keys(quality.Code(k)+1)+"Slots",quality.Intervals5min(k),"intervals",0,quality.Description(k));
    end
    add("TotalSlots",total,"intervals",0,"Five-minute slots on the preprocessing output grid");
    add("DirectShare",100*quality.Intervals5min(quality.Code==1)/total,"percent",2,"Direct five-minute readings");
    add("LinearKWh",quality.Energy_kWh(quality.Code==4),"kWh",2,"Linear interpolation only");

    % A boundary gap touches either end of the actual preprocessing output.
    % Count a gap spanning both boundaries only once.
    boundary=gaps.StartUTC==settings.startUTC | gaps.EndUTC==settings.endUTC;
    add("GapCount",height(gaps),"gaps",0,"Contiguous unresolved runs");
    add("BoundaryGaps",nnz(boundary),"gaps",0,"Touch the beginning or end of the preprocessing period");
    interior=gaps(~boundary,:);
    longest=NaN; stamp=NaN; localDate="n/a";
    if ~isempty(interior)
        [longest,j]=max(interior.MissingMinutes); % earliest in case of a tie
        stamp=posixtime(interior.StartLocal(j));
        localDate=string(interior.StartLocal(j),"d MMMM yyyy","en_US");
    end
    add("LongestInteriorMinutes",longest,"min",0,"Longest unresolved interior gap");
    add("LongestInteriorDate",stamp,"epoch seconds",0,localDate);
    scope="selected preprocessing period";
    if settings.automaticTimeRange, scope="full archive"; end
    add("ArchiveScope",double(settings.automaticTimeRange),"flag",0,scope);
    add("NightStart",cfg.nightStartHour,"local hour",0,string(sprintf('%02d:00',cfg.nightStartHour)));
    add("NightEnd",cfg.nightEndHour,"local hour",0,string(sprintf('%02d:00',cfg.nightEndHour)));
    add("InterpolationLimit",settings.maxGap_min,"min",[], "Maximum duration of a bounded interpolation");
    add("EndLabels",double(settings.sampleLabel=="end"),"flag",0,settings.sampleLabel);
    add("PreferLong",double(settings.longOverlapPolicy=="preferLong"),"flag",0,settings.longOverlapPolicy);
    stamps=[settings.startUTC;settings.endUTC;datetime('now','TimeZone','UTC')];
    stamps.Format='yyyy-MM-dd''T''HH:mm:ss''Z''';
    T.PeriodStartUTC=repmat(string(stamps(1)),height(T),1);
    T.PeriodEndUTCExclusive=repmat(string(stamps(2)),height(T),1);
    T.GeneratedUTC=repmat(string(stamps(3)),height(T),1);
    function add(key,value,unit,places,context)
        d="NA";
        if isfinite(value)
            if isempty(places), d=string(value); else, d=string(sprintf('%.*f',places,value)); end
        end
        T(end+1,:)={key,value,unit,d,context};
    end
end

function publishThesisResults(metrics,folder)
    if ~isfolder(folder), mkdir(folder); end
    destination=fullfile(folder,'Fronius_preprocessing.csv');
    temporary=[tempname(folder) '.csv'];
    cleanup=onCleanup(@() removeTemporaryFile(temporary)); %#ok<NASGU>
    writetable(metrics,temporary,'Encoding','UTF-8','QuoteStrings',false);
    [ok,message]=movefile(temporary,destination,'f');
    assert(ok,'Could not publish thesis results to %s: %s',destination,message);
    fprintf('Thesis results (%d metrics): %s\n',height(metrics),destination);
end

function removeTemporaryFile(path)
    if isfile(path), delete(path); end
end

function T = periodReport(F15,F5,zone,period)
t=F15.Time; t.TimeZone=zone;
[G,starts]=findgroups(dateshift(t,'start',period));
if strcmp(period,'day'), stops=starts+caldays(1); else, stops=starts+calmonths(1); end
expected=seconds(stops-starts)/900;
available=splitapply(@numel,F15.pv_fronius_kWh,G);
complete=splitapply(@(v)nnz(isfinite(v)),F15.pv_fronius_kWh,G);
known15=splitapply(@sumKnown,F15.pv_fronius_kWh,G);
% Each quarter contains exactly three 5-min bins; groups have same boundaries.
known5=splitapply(@sumKnown,F5.pv_fronius_kWh,repelem(G,3));
T=table(starts,expected,available,complete,100*complete./expected, ...
    complete==expected,known5,known15, ...
    'VariableNames',{'PeriodStartLocal','ExpectedBins','AvailableBins','CompleteBins', ...
    'Coverage_pct','FullPeriod','KnownEnergy_kWh','CompleteQuarterEnergy_kWh'});
end

function y=sumKnown(v)
if any(isfinite(v)), y=sum(v,'omitnan'); else, y=NaN; end
end
