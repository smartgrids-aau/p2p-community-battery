%% Hoymiles AC-PV counter preprocessing
% Purpose      Convert Shed and Fence cumulative PV yield into quarter-hour
%              energy and mean AC power for producer reconstruction.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Place in AC_PV_Preprocessing and run the complete file in MATLAB.
%              Section 1 controls whether MATLAB prompts for the input folder.
% Input        Hoymiles_Shed.csv and Hoymiles_Fence.csv in the selected folder.
%              The default project location is #Data_Input/Hoymiles.
%              Optional export_report.csv next to each input. A report can
%              cover one inverter even when both source files are present.
% Output       ac_pv_results/Hoymiles_preprocessed.mat for AC_PV_synchronization.
%              Hoymiles_Output_Index.csv maps the CSV outputs to MAT variables.
%              thesis_results/Hoymiles_preprocessing.csv contains the full-recording
%              coverage and pending energy for the thesis table and text.
% Conventions  Native Unix milliseconds, cumulative yield in kWh by default.
%              UTC interval starts, kWh per quarter and mean power in W.
%              Day and month summaries follow the Europe/Vienna calendar.
% Quality      The first counter value is an offset. Only counter differences
%              supply energy. Unresolved quarters retain known partial energy.
%              Pre-recording zeros in the synchronization interface are flagged
%              commissioning assumptions. RecordingSupported excludes them.
% AI support   AI tools assisted with restructuring, SQL export checks,
%              documenting quality assumptions, revising diagnostic figures and
%              exporting the full-recording results used in the thesis.

%% 1. Configuration and data sources
clearvars; clc; close all;
cfg.selectFilesAgain = false; % choose the Hoymiles input folder; false reuses #Data_Input/Hoymiles

localZone = 'Europe/Vienna';
automaticTimeRange = true; % union of both recorded time ranges, rounded outward
startLocal = datetime(2025,9,1,'TimeZone',localZone); % used only if false
endLocal = datetime(2026,9,1,'TimeZone',localZone);   % exclusive
makePlots = true;
writeFiles = true;
writeExcel = false; % MAT and CSV are canonical
cfg.writeThesisResults = true; % publish after a successful run with writeFiles enabled
cfg.thesisResultsFolder = 'thesis_results'; % relative to the project folder

% Initial settings: kWh input, both first timestamps are commissioning proxies.
% Initial nonzero counter values are offsets, NOT energy added to the first bin.
cfg.counterScaleTo_kWh = 1;
cfg.smallDecrease_kWh = 0.005;  % max permitted drop below running maximum
cfg.counterTol_kWh = 1e-8;      % floating-point tolerance only
cfg.maxPositiveGap_min = 30;    % standard positive-gap interpolation limit
cfg.maxLowEnergyGap_hours = 12; % additional bounded-energy exception
cfg.maxLowEnergyGap_kWh = 0.002; % 2 Wh per source gap; maximum 8 W contribution per bin
cfg.longZeroReview_hours = 18;  % conservative review / stale-plateau threshold
cfg.normalGap_min = [5 12];     % Shed, Fence; distinguish routine sampling from gaps
cfg.maxApparentPower_kW = [5 1]; % anomaly thresholds, NOT actual inverter ratings
cfg.requireGoodQuality = true;  % q == 0; even good q can contain stale readings

scriptFolder = fileparts(mfilename('fullpath'));
assert(~isempty(scriptFolder),'Save the script before running it.');
projectFolder = fileparts(scriptFolder);
outFolder = fullfile(scriptFolder,'ac_pv_results');
inputFiles = selectHoymilesFiles(projectFolder,cfg.selectFilesAgain);
if isempty(inputFiles)
    fprintf('Hoymiles input selection cancelled.\n');
    return
end
assert(cfg.counterScaleTo_kWh>0 && cfg.smallDecrease_kWh>=0 && ...
    cfg.counterTol_kWh>0 && cfg.maxPositiveGap_min>0 && ...
    cfg.maxLowEnergyGap_hours>=0 && cfg.maxLowEnergyGap_kWh>=0 && ...
    cfg.longZeroReview_hours>0 && all(cfg.normalGap_min>0) && ...
    all(cfg.normalGap_min<=cfg.maxPositiveGap_min) && ...
    all(cfg.maxApparentPower_kW>0),'Invalid preprocessing configuration.');

%% 2. Import, validate and correct cumulative counters
names = ["Shed";"Fence"];
rawData = cell(2,1); importStats = cell(2,1);
for d = 1:2
    fprintf('Source %s: %s\n',char(names(d)),inputFiles{d});
    [rawData{d},importStats{d}] = importCounter(inputFiles{d},cfg);
    fprintf('%s: %d valid unique samples, %s to %s UTC\n', ...
        char(names(d)),height(rawData{d}),char(string(rawData{d}.Time(1))), ...
        char(string(rawData{d}.Time(end))));
end
RawShed = rawData{1}; RawFence = rawData{2};
% First recorded sample is a commissioning proxy, not a measured zero baseline.
% The initial nonzero counter is excluded from all allocated energy.
SourceAudit = table(names,string(inputFiles(:)),[height(RawShed);height(RawFence)], ...
    [RawShed.Time(1);RawFence.Time(1)],[RawShed.Time(end);RawFence.Time(end)], ...
    [RawShed.CounterRaw_kWh(1);RawFence.CounterRaw_kWh(1)], ...
    repmat("AC-OUT",2,1),repmat("First observation (commissioning proxy)",2,1), ...
    'VariableNames',{'Inverter','File','ValidRows','FirstUTC','LastUTC', ...
    'InitialCounter_kWh','Connection','CommissioningBasis'});

% Match each CSV independently to the adjacent SQL report. Missing report
% rows are common after separate exports and are recorded as unverified.
SQLExportAudit = [checkExportReport(inputFiles{1},names(1),importStats{1}); ...
                  checkExportReport(inputFiles{2},names(2),importStats{2})];
disp(SQLExportAudit);

%% 3. Define shared UTC 15-minute grid
first = min([RawShed.ts_s(1),RawFence.ts_s(1)]);
last = max([RawShed.ts_s(end),RawFence.ts_s(end)]);
step_s = 900;
rawGridStart = floor(first/step_s)*step_s;
rawGridEnd = ceil(last/step_s)*step_s;
if automaticTimeRange
    outputStart = rawGridStart;
    outputEnd = rawGridEnd;
else
    outputStart = posixtime(startLocal);
    outputEnd = posixtime(endLocal);
end
assert(isfinite(outputStart) && isfinite(outputEnd) && outputEnd>outputStart && ...
    mod(outputStart,step_s)==0 && mod(outputEnd,step_s)==0, ...
    'Select a positive period with boundaries on the UTC 15-minute grid.');
% Work on the whole raw range even when the requested export is shorter.
% This keeps gap bounds and the full energy-conservation ledger intact.
gridStart = min(rawGridStart,outputStart);
gridEnd = max(rawGridEnd,outputEnd);
grid_s = (gridStart:step_s:gridEnd-step_s)';
keep = grid_s>=outputStart & grid_s<outputEnd;
inArchive = grid_s>=rawGridStart & grid_s<rawGridEnd;
fprintf('Output grid: %s to %s UTC (end exclusive), %d intervals\n', ...
    char(string(utcTime(outputStart))),char(string(utcTime(outputEnd))),nnz(keep));

%% 4. Gap detection and energy-conserving interval synchronization
% QualityCode: 0 unresolved; 1 routine counter interpolation;
% 2 unchanged counter across extended sampling interval;
% 3 short positive-energy gap; 6 fully before first recorded timestamp;
% 7 bounded low-energy gap interpolation (not a measured time profile).
% Codes 4/5 reserved for future reference-based and frozen-counter reconstruction.
% A mixed first interval is flagged separately. Any incomplete bin is NaN,
% but its already-known energy and duration remain available for reconstruction.
results = cell(2,1); gaps = cell(2,1); summaries = cell(2,1);
for d = 1:2
    [results{d},gaps{d},summaries{d}] = processCounter(rawData{d}, ...
        importStats{d},names(d),grid_s,step_s,keep,inArchive,cfg,d);
end
HoymilesShed15 = results{1}; HoymilesFence15 = results{2};
GapReport = [gaps{1};gaps{2}];
UnresolvedGaps = GapReport(GapReport.RequiresReview,:);
Summary = [summaries{1};summaries{2}];
ThesisMetrics = fullRecordingMetrics(Summary,UnresolvedGaps,localZone,rawGridStart,rawGridEnd);
assert(isequal(HoymilesShed15.Time,HoymilesFence15.Time),'Grid mismatch.');
Hoymiles15 = table(HoymilesShed15.Time, ...
    HoymilesShed15.pv_hoymiles_kWh,HoymilesFence15.pv_hoymiles_kWh, ...
    HoymilesShed15.pv_hoymiles_W,HoymilesFence15.pv_hoymiles_W, ...
    HoymilesShed15.pv_hoymiles_kWh+HoymilesFence15.pv_hoymiles_kWh, ...
    HoymilesShed15.pv_hoymiles_W+HoymilesFence15.pv_hoymiles_W, ...
    HoymilesShed15.Complete & HoymilesFence15.Complete, ...
    'VariableNames',{'Time','pv_hoymiles_shed_kWh','pv_hoymiles_fence_kWh', ...
    'pv_hoymiles_shed_W','pv_hoymiles_fence_W','pv_hoymiles_kWh', ...
    'pv_hoymiles_W','Complete'});
QualityReport = [qualitySummary(HoymilesShed15,names(1)); ...
                 qualitySummary(HoymilesFence15,names(2))];

Daily = [periodReport(HoymilesShed15,names(1),localZone,'day'); ...
         periodReport(HoymilesFence15,names(2),localZone,'day')];
Monthly = [periodReport(HoymilesShed15,names(1),localZone,'month'); ...
           periodReport(HoymilesFence15,names(2),localZone,'month')];
Metadata = struct('Version','V4','SchemaRevision','2026-12','Connection','AC-OUT','TimeZone','UTC', ...
    'TimestampConvention','Interval start','IntervalSeconds',900, ...
    'EnergyUnit','kWh','PowerUnit','W','CommissioningAssumption', ...
    'Zero generation before first counter observation; initial counter excluded.');

Hoymiles15.RecordingSupported = HoymilesShed15.RecordingSupported & HoymilesFence15.RecordingSupported;
Hoymiles15.RecordingSupportedEnergy_kWh = Hoymiles15.pv_hoymiles_kWh;
Hoymiles15.RecordingSupportedEnergy_kWh(~Hoymiles15.RecordingSupported) = NaN;

%% 5. Diagnostics and energy accounting
% Full-export accounting is independent of the selected output range:
% corrected counter delta = known allocated energy + unresolved gap energy.
% This is a bookkeeping check, NOT evidence that the imputed profile is valid.
disp(Summary(:,{'Inverter','RawRows','ValidRows','InitialCounter_kWh', ...
    'RawCounterIncrease_kWh','CorrectedCounterIncrease_kWh','KnownAllocated_kWh', ...
    'UnresolvedGapEnergy_kWh','AccountingResidual_kWh','FrozenGaps', ...
    'PositiveGaps','UnresolvedIntervals','OutputKnownPartial_kWh'}));
disp(Summary(:,{'Inverter','LowEnergyGaps','LowEnergyGapHours', ...
    'LowEnergyGapEnergy_kWh','LowEnergyOutputIntervals'}));
disp(UnresolvedGaps(UnresolvedGaps.FrozenCounter | UnresolvedGaps.Duration_hours>=12,:));
disp(QualityReport);
disp(SourceAudit); disp(Monthly);
fprintf('Hoymiles thesis figures over the full local recordings:\n');
disp(ThesisMetrics(:,{'Key','Display','Unit','Context'}));
if any(Summary.UnresolvedIntervals>0)
    warning('Unresolved quarters remain; preserve GapReport for AC-PV synchronization.');
end
fprintf('Pre-first-observation zeros are commissioning assumptions; verify dates and initial offsets.\n');
if makePlots
    for d = 1:2
        plotDiagnostics(rawData{d},results{d},gaps{d},names(d),cfg,d,localZone);
        plotMonthly(Monthly(Monthly.Inverter==names(d),:),names(d));
    end
end

%% 6. Export (MAT, CSV and optional XLSX)
if writeFiles
    if ~isfolder(outFolder), mkdir(outFolder); end
    T = {HoymilesShed15,HoymilesFence15,Hoymiles15,GapReport,UnresolvedGaps, ...
        Summary,QualityReport,SourceAudit,Daily,Monthly,RawShed,RawFence,SQLExportAudit,ThesisMetrics};
    files = {'Hoymiles_Shed_15min','Hoymiles_Fence_15min','Hoymiles_15min', ...
        'Hoymiles_GapAudit','Hoymiles_UnresolvedGaps','Hoymiles_Summary','Hoymiles_Quality', ...
        'Hoymiles_SourceAudit','Hoymiles_Daily','Hoymiles_Monthly','Hoymiles_Shed_Counter', ...
        'Hoymiles_Fence_Counter','Hoymiles_SQL_Export_Audit','Hoymiles_ThesisMetrics'};
    sheets = {'Shed 15min','Fence 15min','Combined 15min','All gaps','Unresolved gaps', ...
        'Summary','Quality','Source audit','Daily','Monthly','Shed counter','Fence counter','SQL export audit','Thesis metrics'};
    variables = ["HoymilesShed15";"HoymilesFence15";"Hoymiles15";"GapReport";"UnresolvedGaps"; ...
        "Summary";"QualityReport";"SourceAudit";"Daily";"Monthly";"RawShed";"RawFence";"SQLExportAudit";"ThesisMetrics"];
    OutputIndex = table(string(files(:))+".csv",variables,cellfun(@height,T(:)), ...
        'VariableNames',{'File','MATVariable','Rows'});
    save(fullfile(outFolder,'Hoymiles_preprocessed.mat'), ...
        'HoymilesShed15','HoymilesFence15','Hoymiles15','GapReport','UnresolvedGaps', ...
        'Summary','QualityReport','RawShed','RawFence','cfg','automaticTimeRange', ...
        'outputStart','outputEnd','localZone','Daily','Monthly','SourceAudit','Metadata', ...
        'inputFiles','SQLExportAudit','ThesisMetrics','OutputIndex','-v7.3');
    for k=1:numel(T)
        writetable(utcTextTable(T{k}),fullfile(outFolder,[files{k} '.csv']));
    end
    writetable(OutputIndex,fullfile(outFolder,'Hoymiles_Output_Index.csv'));
    if writeExcel
        xlsx = fullfile(outFolder,'Hoymiles_preprocessed.xlsx');
        if isfile(xlsx), delete(xlsx); end % avoid stale rows from prior exports
        for k=1:numel(T)
            writetable(utcTextTable(T{k}),xlsx,'Sheet',sheets{k});
        end
    end
    if makePlots
        f=findall(groot,'Type','figure');
        for k=1:numel(f)
            name=string(f(k).Name);
            if startsWith(name,"Hoymiles")
                stem=char(regexprep(name,'[^a-zA-Z0-9]+','_'));
                savefig(f(k),fullfile(outFolder,[stem '.fig']));
                exportgraphics(f(k),fullfile(outFolder,[stem '.png']),'Resolution',200);
            end
        end
    end
    fprintf('Results saved to: %s\n',outFolder);
    if cfg.writeThesisResults
        publishThesisResults(ThesisMetrics,fullfile(projectFolder,cfg.thesisResultsFolder));
    end
end

%% Local functions
function inputFiles=selectHoymilesFiles(projectFolder,chooseFolder)
root=fullfile(projectFolder,'#Data_Input','Hoymiles');
desktop=usejava('desktop');
if desktop && (chooseFolder || ~isfolder(root))
    startFolder=projectFolder;
    if isfolder(root), startFolder=root; end
    root=uigetdir(startFolder,'Select the folder containing the Shed and Fence CSV exports');
    if isequal(root,0), inputFiles={}; return; end
end
assert(isfolder(root),'Hoymiles input folder missing: %s',root);
labels={'Shed','Fence'};
legacyNames={'Hoymiles_Geräteschuppen.csv','Hoymiles_Zaun.csv'};
inputFiles=cell(2,1);
for d=1:2
    expected=fullfile(root,['Hoymiles_' labels{d} '.csv']);
    legacy=fullfile(root,legacyNames{d});
    if isfile(expected)
        inputFiles{d}=expected;
    elseif isfile(legacy)
        inputFiles{d}=legacy;
    else
        if ~desktop, error('Expected Hoymiles export at %s.',expected); end
        [name,folder]=uigetfile('*.csv',['Select Hoymiles ' labels{d}],fullfile(root,'*.csv'));
        if isequal(name,0), inputFiles={}; return; end
        inputFiles{d}=fullfile(folder,name);
    end
end
assert(~strcmpi(inputFiles{1},inputFiles{2}),'Select distinct shed and fence exports.');
end

function audit = checkExportReport(file,name,stats)
    [folder,stem,ext] = fileparts(file);
    csvName = string([stem ext]);
    reportFile = fullfile(folder,'export_report.csv');
    audit = table(name,csvName,stats.RawRows,NaN,"Report unavailable", ...
        'VariableNames',{'Inverter','File','InputRows','ReportedRows','Status'});
    if ~isfile(reportFile), return; end
    opts = detectImportOptions(reportFile,'Delimiter',',','TextType','string');
    required = {'file','expected_rows','exported_rows','first_utc','last_utc','null_values'};
    assert(all(ismember(required,opts.VariableNames)),'Invalid SQL report: %s',reportFile);
    opts = setvartype(opts,{'file','first_utc','last_utc'},'string');
    opts = setvartype(opts,{'expected_rows','exported_rows','null_values'},'double');
    opts.SelectedVariableNames = required;
    report = readtable(reportFile,opts);
    match = report(strcmpi(report.file,csvName),:);
    if isempty(match)
        audit.Status = "File absent from report";
        return
    end
    assert(height(match)==1,'Duplicate SQL report entries for %s.',csvName);
    limits = datetime([match.first_utc;match.last_utc], ...
        'InputFormat','yyyy-MM-dd''T''HH:mm:ss.SSS''Z''','TimeZone','UTC');
    assert(match.expected_rows==stats.RawRows && match.exported_rows==stats.RawRows && ...
        match.null_values==stats.NullRows && isequal(round(posixtime(limits)*1000), ...
        [stats.FirstRaw_ms;stats.LastRaw_ms]), ...
        'SQL report disagrees with %s. Verify that the report and CSV belong together.',csvName);
    audit.ReportedRows = match.exported_rows;
    audit.Status = "Row count, bounds and null count verified";
end

function T = periodReport(B,name,zone,period)
    t=B.Time; t.TimeZone=zone;
    [g,starts]=findgroups(dateshift(t,'start',period));
    if strcmp(period,'day'), stops=starts+caldays(1); else, stops=starts+calmonths(1); end
    expected=seconds(stops-starts)/900;
    available=splitapply(@numel,B.Complete,g);
    complete=splitapply(@nnz,B.Complete,g);
    known=splitapply(@sum,B.KnownEnergy_kWh,g);
    completeE=splitapply(@sumFinite,B.pv_hoymiles_kWh,g);
    supported=splitapply(@nnz,B.RecordingSupported,g);
    pre=splitapply(@nnz,B.FullyPreCommissioning,g);
    T=table(repmat(name,numel(starts),1),starts,expected,available,complete, ...
        100*complete./expected,complete==expected,known,completeE,pre,supported,100*supported./expected, ...
        'VariableNames',{'Inverter','PeriodStartLocal','ExpectedBins','AvailableBins', ...
        'CompleteBins','Coverage_pct','FullPeriod','KnownEnergy_kWh', ...
        'CompleteQuarterEnergy_kWh','AssumedPreCommissioningBins','RecordingSupportedBins','RecordingSupported_pct'});
end

function y=sumFinite(v)
    if any(isfinite(v)), y=sum(v,'omitnan'); else, y=NaN; end
end

function plotMonthly(M,name)
    figure('Name',char("Hoymiles " + name + " monthly generation"),'Color','w','Units','pixels','Position',[40 40 1600 900]);
    bar(M.PeriodStartLocal,M.KnownEnergy_kWh); grid on; hold on;
    partial=~M.FullPeriod;
    plot(M.PeriodStartLocal(partial),M.KnownEnergy_kWh(partial),'rx','MarkerSize',8);
    ylabel('Known energy [kWh/month]');
    title("Hoymiles " + name + " - monthly generation (red x: incomplete month)");
end

function t = utcTime(s)
    t = datetime(s,'ConvertFrom','posixtime','TimeZone','UTC', ...
        'Format','yyyy-MM-dd HH:mm:ss.SSS');
end

function [R,S] = importCounter(file,cfg)
    opts = detectImportOptions(file,'Delimiter',',','TextType','string');
    required = {'ts_ms','val','q'};
    assert(all(ismember(required,opts.VariableNames)), ...
        'Missing ts_ms, val or q in %s.',file);
    opts = setvartype(opts,required,'double');
    opts.SelectedVariableNames = required;
    A = readtable(file,opts);
    S.RawRows = height(A);
    assert(height(A)>=2,'Insufficient raw data in %s.',file);
    assert(all(isfinite(A.ts_ms) & A.ts_ms==round(A.ts_ms)), ...
        'Invalid Unix millisecond timestamp in %s.',file);
    S.FirstRaw_ms = min(A.ts_ms);
    S.LastRaw_ms = max(A.ts_ms);
    S.NullRows = nnz(ismissing(A.val));
    S.OutOfOrderRows = nnz(diff(A.ts_ms)<0);
    validCounter = isfinite(A.val) & A.val>=0;
    goodQuality = isfinite(A.q) & A.q==0;
    S.InvalidCounterRows = nnz(~validCounter);
    S.BadQualityRows = nnz(~goodQuality);
    valid = validCounter & (~cfg.requireGoodQuality | goodQuality);
    S.RejectedRows = nnz(~valid);
    A = sortrows(A(valid,:),'ts_ms');
    assert(height(A)>=2,'Insufficient valid samples in %s.',file);
    [stamp,firstIdx,g] = unique(A.ts_ms,'first'); % sorted by default
    c = A.val*cfg.counterScaleTo_kWh;
    cMin = accumarray(g,c,[],@min); cMax = accumarray(g,c,[],@max);
    assert(all(cMax-cMin<=cfg.counterTol_kWh), ...
        'Conflicting duplicate counters in %s. Resolve before processing.',file);
    S.DuplicateRows = height(A)-numel(stamp);
    c = c(firstIdx);
    assert(numel(c)>=2,'Insufficient unique timestamps in %s.',file);
    cc = cummax(c);
    if any(cc-c>cfg.smallDecrease_kWh+cfg.counterTol_kWh)
        i = find(cc-c>cfg.smallDecrease_kWh+cfg.counterTol_kWh,1);
        error('Counter reset/large decrease at %s in %s. Inspect before processing.', ...
            char(string(utcTime(stamp(i)/1000))),file);
    end
    S.NegativeSteps = nnz(diff(c)<-cfg.counterTol_kWh);
    S.CorrectedSamples = nnz(cc-c>cfg.counterTol_kWh);
    S.NegativeStepEnergy_kWh = -sum(min(diff(c),0));
    R = table(utcTime(stamp/1000),stamp/1000,c,cc,A.q(firstIdx), ...
        cc-c>cfg.counterTol_kWh,'VariableNames', ...
        {'Time','ts_s','CounterRaw_kWh','CounterCorrected_kWh','q','Corrected'});
end

function [T,G,S] = processCounter(R,I,name,grid,step,keep,inArchive,cfg,d)
    t = R.ts_s; c = R.CounterCorrected_kWh; n = numel(t)-1;
    dt = diff(t); de = diff(c); p = de.*3600./dt;
    assert(all(dt>0 & de>=0),'Counter data is not monotonic.');
    % Identify full plateau + recovery jump BEFORE allowing zero interpolation.
    % Each marked event spans source differences j..i (time t(j)..t(i+1)).
    mergedEnd = zeros(n,1); mergedReason = strings(n,1);
    candidates = find(p>cfg.maxApparentPower_kW(d) | ...
        (dt>cfg.maxPositiveGap_min*60 & de>cfg.counterTol_kWh));
    for h = 1:numel(candidates)
        i = candidates(h); j = i;
        while j>1 && de(j-1)<=cfg.counterTol_kWh
            j=j-1;
        end
        if p(i)>cfg.maxApparentPower_kW(d)
            mergedEnd(j)=i; mergedReason(j)="ImplausiblePowerJump";
        elseif t(i)-t(j)>=cfg.longZeroReview_hours*3600
            % A long, unchanged plateau followed by a positive gap might
            % contain stale values even without an implausible recovery power.
            mergedEnd(j)=i; mergedReason(j)="LongPlateauBeforePositiveGap";
        end
    end
    % Allocate by overlap of each source interval with the UTC bins.
    % This is exactly linear cumulative-counter interpolation for valid data.
    N = numel(grid); grid0 = grid(1);
    knownE=zeros(N,1); gap_s=zeros(N,1);
    method=zeros(N,1,'uint8'); corrected=false(N,1);
    frozen=false(N,1); extendedZero=false(N,1); shortGap=false(N,1);
    lowEnergyGap=false(N,1);
    pre_s=max(0,min(step,t(1)-grid));
    after_s=max(0,min(step,grid+step-t(end)));
    known_s=pre_s; % zero prior to first reading, per commissioning assumption
    % Preallocate one report row per source interval at most.
    ga=zeros(n,1); gb=ga; ge=ga; gp=ga; gn=ga; gq=ga;
    gt=strings(n,1); gr=false(n,1); gf=false(n,1); ng=0;
    unresolvedEnergy=0; i=1;
    while i<=n
        j=i; typ="Routine"; code=1; bad=false; isFrozen=false;
        if mergedEnd(i)>0
            j=mergedEnd(i); typ=mergedReason(i); bad=true; isFrozen=true; code=0;
        elseif de(i)<=cfg.counterTol_kWh && dt(i)>cfg.longZeroReview_hours*3600
            typ="LongZeroReview"; bad=true; code=0;
        elseif dt(i)>cfg.maxPositiveGap_min*60 && de(i)>cfg.counterTol_kWh
            if dt(i)<=cfg.maxLowEnergyGap_hours*3600 && ...
                    de(i)<=cfg.maxLowEnergyGap_kWh+cfg.counterTol_kWh
                typ="LowEnergyGap"; code=7;
            else
                typ="PositiveGap"; bad=true; code=0;
            end
        elseif dt(i)>cfg.normalGap_min(d)*60
            if de(i)<=cfg.counterTol_kWh
                typ="ZeroCounterGap"; code=2;
            else
                typ="ShortPositiveGap"; code=3;
            end
        end
        a=t(i); b=t(j+1); energy=c(j+1)-c(i);
        idx=(floor((a-grid0)/step)+1:ceil((b-grid0)/step))';
        idx=idx(idx>=1 & idx<=N);
        ov=max(0,min(b,grid(idx)+step)-max(a,grid(idx)));
        use=ov>0; idx=idx(use); ov=ov(use);
        assert(abs(sum(ov)-(b-a))<1e-4,'Source interval not fully covered.');
        if bad
            gap_s(idx)=gap_s(idx)+ov;
            frozen(idx)=frozen(idx)|isFrozen;
            unresolvedEnergy=unresolvedEnergy+energy;
        else
            knownE(idx)=knownE(idx)+energy.*ov./(b-a);
            known_s(idx)=known_s(idx)+ov;
            method(idx)=max(method(idx),uint8(code));
            extendedZero(idx)=extendedZero(idx)|(code==2);
            shortGap(idx)=shortGap(idx)|(code==3);
            lowEnergyGap(idx)=lowEnergyGap(idx)|(code==7);
        end
        if any(R.Corrected(i:j+1)), corrected(idx)=true; end
        if typ~="Routine"
            ng=ng+1; ga(ng)=a; gb(ng)=b; ge(ng)=energy;
            gp(ng)=max(p(i:j)); gn(ng)=j-i+1; gt(ng)=typ;
            gr(ng)=bad; gf(ng)=isFrozen; gq(ng)=code;
        end
        i=j+1;
    end
    % The full internal grid must partition into known, gap and after-recording time.
    tol_s=1e-4;
    assert(all(abs(known_s+gap_s+after_s-step)<tol_s), ...
        'Interval coverage does not balance.');
    complete=abs(known_s-step)<tol_s;
    pre=pre_s>tol_s; fullPre=abs(pre_s-step)<tol_s;
    partialFirst=pre & ~fullPre;
    firstBoundary=grid<=t(1) & t(1)<grid+step;
    quality=method; quality(fullPre)=6; quality(~complete)=0;
    assert(all(quality(complete)>0),'Unclassified complete interval.');
    E=knownE; E(~complete)=NaN;
    P=E*3600/step*1000;
    T=table(utcTime(grid),E,P,quality,knownE,known_s,gap_s,pre_s,after_s, ...
        corrected,method>0,extendedZero,shortGap,lowEnergyGap,false(N,1),frozen,pre,fullPre, ...
        partialFirst,firstBoundary,after_s>tol_s,~complete,complete, ...
        'VariableNames',{'Time','pv_hoymiles_kWh','pv_hoymiles_W','QualityCode', ...
        'KnownEnergy_kWh','KnownSeconds','GapSeconds','PreCommissioningSeconds', ...
        'AfterLastMeasurementSeconds','CounterCorrected','Interpolated', ...
        'ZeroCounterGap','ShortPositiveGap','LowEnergyGap','Reconstructed','FrozenCounter', ...
        'PreCommissioning','FullyPreCommissioning','PartialFirstInterval', ...
        'FirstCounterBoundary','AfterLastMeasurement','Unresolved','Complete'});
    % A complete quarter may contain assumed zero seconds before recording.
    % Keep a stricter series for analyses that require counter coverage.
    T.RecordingSupported = complete & ~pre;
    T.RecordingSupportedEnergy_kWh = E;
    T.RecordingSupportedEnergy_kWh(~T.RecordingSupported) = NaN;
    a=ga(1:ng); b=gb(1:ng); e=ge(1:ng); review=gr(1:ng); fr=gf(1:ng);
    selectedStart=grid(find(keep,1,'first'));
    selectedEnd=grid(find(keep,1,'last'))+step;
    G=table(repmat(name,ng,1),(1:ng)',utcTime(a),utcTime(b),(b-a)/3600,e, ...
        gp(1:ng),gn(1:ng),gt(1:ng),uint8(gq(1:ng)),review,fr, ...
        a<selectedEnd & b>selectedStart, ...
        'VariableNames',{'Inverter','GapID','StartUTC','EndUTC','Duration_hours', ...
        'Energy_kWh','PeakApparentPower_kW','SourceIntervals','Type','QualityCode', ...
        'RequiresReview','FrozenCounter','IntersectsOutput'});
    % Entire export energy ledger: known allocations include partial edge bins.
    knownTotal=sum(knownE); correctedDelta=c(end)-c(1);
    residual=correctedDelta-knownTotal-unresolvedEnergy;
    assert(abs(residual)<max(1e-7,1e-10*correctedDelta), ...
        'Energy accounting residual exceeds tolerance.');
    assert(abs(sum(e(review))-unresolvedEnergy)<1e-7,'Gap ledger mismatch.');
    low=G.QualityCode==7;
    T=T(keep,:);
    S=table(name,R.Time(1),R.Time(end),I.RawRows,height(R),I.OutOfOrderRows, ...
        I.DuplicateRows,I.InvalidCounterRows,I.BadQualityRows,I.RejectedRows, ...
        median(dt),max(dt)/60,I.NegativeSteps,I.CorrectedSamples, ...
        I.NegativeStepEnergy_kWh,R.CounterRaw_kWh(1), ...
        R.CounterRaw_kWh(end)-R.CounterRaw_kWh(1),correctedDelta, ...
        knownTotal,unresolvedEnergy,residual,nnz(fr),nnz(review & ~fr & e>cfg.counterTol_kWh), ...
        nnz(review & e<=cfg.counterTol_kWh),height(T),nnz(T.Complete), ...
        nnz(T.Unresolved),nnz(T.FullyPreCommissioning), ...
        sum(T.pv_hoymiles_kWh,'omitnan'),sum(T.KnownEnergy_kWh(T.Unresolved)), ...
        nnz(low),sum(G.Duration_hours(low)),sum(G.Energy_kWh(low)),nnz(T.LowEnergyGap & T.Complete), ...
        'VariableNames',{'Inverter','FirstUTC','LastUTC','RawRows','ValidRows', ...
        'OutOfOrderRows','DuplicateRows','InvalidCounterRows','BadQualityRows', ...
        'RejectedRows','MedianSampling_s','MaxSampling_min','NegativeSteps', ...
        'CorrectedSamples','NegativeStepEnergy_kWh','InitialCounter_kWh', ...
        'RawCounterIncrease_kWh','CorrectedCounterIncrease_kWh','KnownAllocated_kWh', ...
        'UnresolvedGapEnergy_kWh','AccountingResidual_kWh','FrozenGaps','PositiveGaps', ...
        'ZeroReviewGaps','OutputIntervals','CompleteIntervals','UnresolvedIntervals', ...
        'PreCommissioningIntervals','OutputCompleteEnergy_kWh','OutputKnownPartial_kWh', ...
        'LowEnergyGaps','LowEnergyGapHours','LowEnergyGapEnergy_kWh','LowEnergyOutputIntervals'});
    % The thesis table covers the union of the two recordings even if the
    % caller requested a shorter or longer output grid.
    S.FullArchiveUnresolvedIntervals = nnz(~complete & inArchive);
    fprintf('%s: %d frozen/suspect events, %d unresolved gaps, %.3f kWh pending reconstruction\n', ...
        char(name),nnz(fr),nnz(review),unresolvedEnergy);
end

function T = fullRecordingMetrics(summary,gaps,zone,start_s,end_s)
    % Publish the same audit quantities for both devices. Unresolved intervals
    % count distinct quarter-hours, while the gap ledger counts counter events.
    T = table('Size',[0 5],'VariableTypes',{'string','double','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context'});
    for k=1:height(summary)
        row = summary(k,:);
        name = row.Inverter;
        first = row.FirstUTC;
        first.TimeZone = zone;
        add(name+"FirstReadingShort",posixtime(first),"epoch seconds",0,string(first,"d MMM yyyy","en_US"));
        add(name+"FirstReadingLong",posixtime(first),"epoch seconds",0,string(first,"d MMMM yyyy","en_US"));
        add(name+"Observations",row.ValidRows,"observations",0,"Valid unique counter readings");
        add(name+"InitialKWh",row.InitialCounter_kWh,"kWh",3,"First observed cumulative yield");
        add(name+"GapCount",nnz(gaps.Inverter==name),"gaps",0,"Events flagged for reconstruction");
        add(name+"UnresolvedQuarters",row.FullArchiveUnresolvedIntervals,"quarters",0,"Before AC-PV synchronization");
        add(name+"PendingKWh",row.UnresolvedGapEnergy_kWh,"kWh",3,"Measured counter increase across flagged gaps");
    end
    add("TotalPendingKWh",sum(summary.UnresolvedGapEnergy_kWh),"kWh",3,"Shed and Fence before synchronization");
    stamps = [utcTime(start_s); utcTime(end_s); datetime('now','TimeZone','UTC')];
    stamps.Format = 'yyyy-MM-dd''T''HH:mm:ss''Z''';
    T.PeriodStartUTC = repmat(string(stamps(1)),height(T),1);
    T.PeriodEndUTCExclusive = repmat(string(stamps(2)),height(T),1);
    T.GeneratedUTC = repmat(string(stamps(3)),height(T),1);

    function add(key,value,unit,places,context)
        T(end+1,:) = {key,value,unit,string(sprintf('%.*f',places,value)),context};
    end
end

function publishThesisResults(metrics,folder)
    if ~isfolder(folder), mkdir(folder); end
    destination = fullfile(folder,'Hoymiles_preprocessing.csv');
    temporary = [tempname(folder) '.csv'];
    cleanup = onCleanup(@() removeTemporaryFile(temporary)); %#ok<NASGU>
    writetable(metrics,temporary,'Encoding','UTF-8','QuoteStrings',false);
    [ok,message] = movefile(temporary,destination,'f');
    assert(ok,'Could not publish thesis results to %s: %s',destination,message);
    fprintf('Thesis results (%d metrics): %s\n',height(metrics),destination);
end

function removeTemporaryFile(path)
    if isfile(path), delete(path); end
end

function Q = qualitySummary(T,name)
    codes=uint8([0;1;2;3;4;5;6;7]);
    labels=["Unresolved";"Routine interpolation";"Unchanged counter gap"; ...
        "Short positive gap";"Reserved: reference reconstruction"; ...
        "Reserved: frozen counter reconstruction";"Before commissioning"; ...
        "Low-energy gap interpolation"];
    count=zeros(numel(codes),1); energy=count; known=count;
    for k=1:numel(codes)
        m=T.QualityCode==codes(k); count(k)=nnz(m);
        energy(k)=sum(T.pv_hoymiles_kWh(m),'omitnan');
        known(k)=sum(T.KnownEnergy_kWh(m));
    end
    energy(codes==0)=NaN; % unavailable is not zero generation
    Q=table(repmat(name,numel(codes),1),codes,labels,count,energy,known, ...
        'VariableNames',{'Inverter','QualityCode','Description','Intervals', ...
        'CompleteEnergy_kWh','KnownEnergy_kWh'});
end

function T = utcTextTable(T)
    for k=1:width(T)
        v=T.Properties.VariableNames{k};
        if isdatetime(T.(v))
            x=T.(v);
            if strcmp(v,'PeriodStartLocal')
                x.Format='yyyy-MM-dd'; % local calendar period, not UTC date
            else
                x.TimeZone='UTC'; x.Format='yyyy-MM-dd''T''HH:mm:ss.SSS''Z''';
            end
            T.(v)=string(x);
        end
    end
end

function plotDiagnostics(R,T,G,name,cfg,d,localZone)
    rawTime=R.Time; rawTime.TimeZone=localZone;
    binTime=T.Time; binTime.TimeZone=localZone;
    p=diff(R.CounterCorrected_kWh).*3600./diff(R.ts_s);
    figure('Name',char("Hoymiles " + name),'Color','w','Units','pixels','Position',[40 40 1600 900]);
    L=tiledlayout(3,2,'TileSpacing','compact','Padding','compact');
    title(L,"Hoymiles " + name + " - preprocessing diagnostics");
    nexttile; plot(rawTime,R.CounterRaw_kWh); grid on; hold on;
    F=G(G.FrozenCounter,:);
    for k=1:height(F)
        x=F.EndUTC(k); x.TimeZone=localZone;
        xline(x,'r:','HandleVisibility','off');
    end
    ylabel('Counter [kWh]'); title('Raw counter and suspect recoveries');
    nexttile; semilogy(rawTime(2:end),max(p,1e-5),'.','MarkerSize',3); hold on;
    yline(cfg.maxApparentPower_kW(d),'r--','Review threshold'); grid on;
    ylabel('Apparent power [kW]'); title('Raw interval-average power (log)');
    nexttile; plot(binTime,T.pv_hoymiles_W); grid on;
    ylabel('Power [W]'); title('Complete 15-minute intervals only');
    nexttile; histogram(diff(R.ts_s)/60,0:0.5:60); grid on;
    xlabel('Sampling interval [min]'); ylabel('Count'); title('Sampling (first 60 min)');
    nexttile;
    day=dateshift(binTime,'start','day'); [days,~,g]=unique(day);
    completeEnergy=T.pv_hoymiles_kWh; completeEnergy(~T.Complete)=0;
    daily=accumarray(g,completeEnergy); missing=accumarray(g,double(~T.Complete));
    yyaxis left; bar(days,daily,1); ylabel('Complete-bin energy [kWh]');
    yyaxis right; plot(days,missing/4); ylabel('Unresolved hours'); grid on;
    title('Daily known generation and unavailable intervals');
    nexttile;
    U=G(G.RequiresReview,:);
    if isempty(U)
        axis off; text(0.1,0.5,'No unresolved source gaps');
    else
        x=U.EndUTC; x.TimeZone=localZone;
        scatter(x,U.Energy_kWh,18+8*sqrt(U.Duration_hours),'filled'); grid on;
        ylabel('Accumulated gap energy [kWh]'); title('Unresolved gaps (size: duration)');
    end
end
