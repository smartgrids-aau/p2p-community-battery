%% Huawei FusionSolar AC-PV measurement preprocessing
% Purpose      Derive AC-IN PV generation from cumulative inverter readings
%              for synchronization with the other AC-coupled PV sources.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  September–December 2026
%
% Run          Place in AC_PV_Preprocessing and run the complete script.
%              Section 1 selects the input folder, gap rules and exports.
%              MATLAB R2020b or newer recommended.
% Input        Monthly FusionSolar workbooks for one inverter in #Data_Input/Huawei.
%              Automatic selection: Huawei - Sun2000 - YYYY-MM.xlsx, sheet "15 Minuten".
% Output       ac_pv_results/Huawei_preprocessed.mat. AC_PV_synchronization.m
%              reads Huawei15. Huawei_Output_Index.csv maps the CSV and workbook
%              reports to their MAT variables. Excel export is optional.
%              thesis_results/Huawei_preprocessing.csv contains the workbook
%              counts, allocation rules and interval quality figures for LaTeX.
% Conventions  Startzeit is treated as the counter reading time. Counter differences
%              are allocated to UTC intervals [start, end). Energy is in kWh;
%              power in Huawei15 is interval-average AC power in W. Calendar reports
%              use Europe/Vienna. Validate the timing assumption against VRM AC-IN.
% Quality      0 unresolved (NaN), 1 adjacent counters, 2 unchanged counter gap
%              with near-zero endpoint power, 3 uniform short-gap allocation.
%              Separate flags identify DST, counter conflicts, resets and high power.
% AI support   AI tools assisted with restructuring the script, documenting the
%              counter and gap rules, indexing the outputs, revising the plots
%              and exporting the figures cited in the thesis.
% Web manual   https://info.support.huawei.com/Energy/info/en_US/solar/docView/EDOC1100612094
clearvars; clc; close all;

%% 1. Configure the analysis and select source workbooks
cfg.selectFilesAgain = true; % choose the Huawei folder; false uses #Data_Input/Huawei
cfg.selectWorkbooksIndividually = false; % true: select a subset of workbooks in MATLAB

localZone = 'Europe/Vienna';
automaticTimeRange = true; % false: use the manual local dates below
startLocal = datetime(2025,9,1,'TimeZone',localZone);
endLocal = datetime(2026,9,1,'TimeZone',localZone); % exclusive
% In automatic mode the first and last usable counter anchors determine coverage.
% Startzeit is provisionally interpreted as the COUNTER READING time.
% Validate timing against VRM AC-IN measurements before final ESS validation.
maxPositiveGap_min = 30; % maximum total span between counters for uniform allocation
maxZeroGap_hours = 18;   % unchanged counter, zero AC power at both ends
maxZeroEndpointPower_W = 1; % absolute AC power at each end of an unchanged-counter gap
counterTol_kWh = 1e-7;  % numeric tolerance only (not meter resolution)
maxACPower_W = 16500;    % review threshold; not a clipping rule
makePlots = true;
writeFiles = true;
cfg.writeThesisResults = true;
cfg.thesisResultsFolder = 'thesis_results'; % relative to the project folder
writeExcel = false; % optional convenience workbook; MAT and CSV are canonical

scriptFolder = fileparts(mfilename('fullpath'));
assert(~isempty(scriptFolder),'Save the script before running it.');
projectFolder = fileparts(scriptFolder);
outFolder = fullfile(scriptFolder,'ac_pv_results');
sourceFiles = selectHuaweiFiles(projectFolder,cfg,localZone);
if isempty(sourceFiles), fprintf('Huawei input selection cancelled.\n'); return; end
files = struct('folder',{},'name',{});
for j=1:numel(sourceFiles)
    [folder,name,ext]=fileparts(sourceFiles{j});
    files(j).folder=folder;
    files(j).name=[name ext];
end
fprintf('Selected Huawei monthly files: %d\n',numel(files));
assert(maxPositiveGap_min>=15 && maxZeroGap_hours>=0 && isfinite(maxZeroEndpointPower_W) ...
    && maxZeroEndpointPower_W>=0,'Invalid gap configuration.');

%% 2. Import all monthly exports and normalize timestamps
raw = table(); fileReport = table();
for j = 1:numel(files)
    path = fullfile(files(j).folder,files(j).name);
    % Header row and columns identified by their exact German labels, not positions.
    sheets = sheetnames(path);
    assert(any(sheets=="15 Minuten"),'Missing sheet 15 Minuten in %s.',files(j).name);
    sheet = '15 Minuten';
    C = readcell(path,'Sheet',sheet);
    headerRow = []; col = [];
    for r = 1:min(20,size(C,1))
        h = cellText(C(r,:));
        h = lower(regexprep(h,'\s+',''));
        names = ["gerätename","startzeit","gesamtenergieertrag(kwh)", ...
            "produktiondiesestages(kwh)","wirkleistungac(kw)"];
        [ok,loc] = ismember(names,h);
        if all(ok), headerRow=r; col=loc; break; end
    end
    assert(~isempty(headerRow),'Required Huawei headers not found in %s.',files(j).name);
    D = C(headerRow+1:end,col);
    stampText = cellText(D(:,2));
    keep = ~ismissing(stampText) & strlength(strip(stampText))>0;
    D = D(keep,:); stampText=stampText(keep);
    assert(~isempty(D),'Empty Huawei export: %s.',files(j).name);
    device = cellText(D(:,1));
    [timeUTC,dstReview] = parseHuaweiTime(stampText,localZone);
    counter = numericColumn(D(:,3));
    daily = numericColumn(D(:,4));
    power = 1000*numericColumn(D(:,5));
    assert(all(mod(posixtime(timeUTC),900)==0),'Off-grid timestamp in %s.',files(j).name);
    source = repmat(string(files(j).name),numel(counter),1);
    T = table(timeUTC,device,counter,daily,power,dstReview,source, ...
        'VariableNames',{'Time','Device','Counter_kWh','DailyYield_kWh', ...
        'ACPower_W','DSTReview','SourceFile'});
    raw = [raw;T]; %#ok<AGROW>
    f = table(string(files(j).name),height(T),min(timeUTC),max(timeUTC), ...
        nnz(~isfinite(counter)),nnz(dstReview), ...
        'VariableNames',{'File','Rows','FirstUTC','LastUTC','MissingCounter','DSTReviewRows'});
    fileReport = [fileReport;f]; %#ok<AGROW>
    fprintf('%s: %d rows\n',files(j).name,height(T));
end
assert(~any(ismissing(raw.Device) | strlength(raw.Device)==0) && ...
    numel(unique(raw.Device))==1,'Exports must belong to exactly one inverter.');
raw = sortrows(raw,'Time');
% Store the month printed in the filename independently of the timestamps in
% the worksheet, which can extend into the next month.
fileReport.WorkbookMonth = workbookMonths(fileReport.File,localZone);

%% 3. Merge overlapping exports and check cumulative energy counters
% Duplicate timestamps are permitted only when their finite counter values agree.
% Conflicting counters are deliberately invalidated, not averaged or overwritten.
[t,gFirst,g] = unique(raw.Time,'first');
M = numel(t);
counter = nan(M,1); daily = nan(M,1); power = nan(M,1);
conflict = false(M,1); dstReview = false(M,1);
counts = accumarray(g,1,[M 1]);
last = gFirst+counts-1;
for k=1:M
    ii = gFirst(k):last(k); % raw is sorted, duplicates contiguous
    c = raw.Counter_kWh(ii); c=c(isfinite(c));
    if ~isempty(c)
        conflict(k) = max(c)-min(c)>counterTol_kWh || any(c<0);
        if ~conflict(k), counter(k)=c(1); end
    end
    d=raw.DailyYield_kWh(ii); d=d(isfinite(d));
    if ~isempty(d) && max(d)-min(d)<=counterTol_kWh, daily(k)=d(1); end
    p=raw.ACPower_W(ii); p=p(isfinite(p));
    % Preserve evidence of zero power only if all available duplicates agree.
    if ~isempty(p) && max(p)-min(p)<=1, power(k)=p(1); end
    dstReview(k)=any(raw.DSTReview(ii));
end
HuaweiRaw = table(t,counter,daily,power,counts,conflict,dstReview, ...
    'VariableNames',{'Time','Counter_kWh','DailyYield_kWh','ACPower_W', ...
    'SourceRows','CounterConflict','DSTReview'});
% Restrict valid anchors to nonnegative finite counters. Missing anchors can be
% bridged only by an accepted counter difference; contradictory ones block it.
anchors=find(isfinite(counter) & counter>=0);
assert(numel(anchors)>=2,'At least two usable cumulative energy readings required.');
% Counter anchors are already aligned to UTC quarter-hour boundaries.
if automaticTimeRange
    startUTC = t(anchors(1)); endUTC = t(anchors(end));
    startLocal = startUTC; startLocal.TimeZone = localZone;
    endLocal = endUTC; endLocal.TimeZone = localZone;
else
    startUTC = startLocal; startUTC.TimeZone = 'UTC';
    endUTC = endLocal; endUTC.TimeZone = 'UTC';
end
assert(endUTC>startUTC && mod(seconds(endUTC-startUTC),900)==0, ...
    'Invalid analysis period.');
assert(mod(posixtime(startUTC),900)==0,'Start must be on the UTC quarter-hour grid.');
fprintf('Output grid (UTC, end exclusive): %s to %s, %d intervals\n', ...
    char(string(startUTC)),char(string(endUTC)),seconds(endUTC-startUTC)/900);

%% 4. Energy-conserving conversion to the common UTC 15-minute grid
% Each energy difference belongs to [previous counter reading, current reading).
% No extrapolation before first/after last counter; no default zero filling.
Time=(startUTC:minutes(15):endUTC-minutes(15))';
N=numel(Time); E=nan(N,1); Q=zeros(N,1,'uint8');
% The 15-minute grid is indexed from 1. Clip bins to the reporting window,
% but divide by the entire counter span so partial-window energy is conserved.
% Q: 0 unresolved, 1 adjacent measured counters, 2 unchanged counter gap,
%    3 uniform allocation of a short positive-energy gap.
review=false(N,1); resetReview=false(N,1); conflictReview=false(N,1);
spanMinutes=nan(N,1); expectedKnown=0;
A=NaT(0,1,'TimeZone','UTC'); B=A; Delta=zeros(0,1); Span=Delta;
Action=strings(0,1);
for j=1:numel(anchors)-1
    a=anchors(j); b=anchors(j+1);
    if t(b)<=startUTC || t(a)>=endUTC, continue; end
    n=round(seconds(t(b)-t(a))/900);
    assert(n>=1,'Non-increasing anchor timestamps.');
    first=round(seconds(t(a)-startUTC)/900)+1;
    final=first+n-1;
    ids=(max(1,first):min(N,final))';
    if isempty(ids), continue; end
    delta=counter(b)-counter(a);
    spanMinutes(ids)=15*n;
    review(ids)=any(dstReview(a:b));
    if any(conflict(a:b))
        action="Conflicting counter; unresolved"; conflictReview(ids)=true;
    elseif delta < -counterTol_kWh
        action="Counter decrease/reset; unresolved"; resetReview(ids)=true;
    else
        delta=max(0,delta); % only floating-point roundoff can reach here negative
        if n==1
            code=1; action="Direct";
        elseif abs(delta)<=counterTol_kWh && 15*n<=60*maxZeroGap_hours && ...
                isfinite(power(a)) && isfinite(power(b)) && ...
                abs(power(a))<=maxZeroEndpointPower_W && abs(power(b))<=maxZeroEndpointPower_W
            code=2; action="Unchanged counter; zero generation";
        % Any other short span uses the uniform allocation rule, including a
        % flat counter whose endpoint power does not establish a zero gap.
        elseif 15*n<=maxPositiveGap_min
            code=3; action="Short gap; uniform energy allocation";
        else
            code=0; action="Long or unverified gap; unresolved";
        end
        if code>0
            assert(all(isnan(E(ids))),'Unexpected overlapping allocations.');
            E(ids)=delta/n; Q(ids)=code;
            expectedKnown=expectedKnown+delta*numel(ids)/n;
        end
    end
    if n~=1 || action~="Direct"
        A(end+1,1)=t(a); B(end+1,1)=t(b); Delta(end+1,1)=delta; %#ok<SAGROW>
        Span(end+1,1)=n*15; Action(end+1,1)=action; %#ok<SAGROW>
    end
end
allocationReport=table(A,B,Span,Delta,Action,'VariableNames', ...
    {'StartUTC','EndUTC','SpanMinutes','CounterDifference_kWh','Action'});
% DST transitions are flags for review; missing hours are never invented.
localTime=Time; localTime.TimeZone=localZone;
localEnd=localTime+minutes(15);
review=review | (isdst(localTime)~=isdst(localEnd));
[hasStart,idxStart]=ismember(Time,t); [hasEnd,idxEnd]=ismember(Time+minutes(15),t);
cStart=nan(N,1); cEnd=cStart;
cStart(hasStart)=counter(idxStart(hasStart)); cEnd(hasEnd)=counter(idxEnd(hasEnd));
% 1 kWh in 15 minutes corresponds to 4000 W average AC power. The source
% workbook power is used independently to corroborate unchanged-counter gaps.
complete=isfinite(E); highPower=4000*E>maxACPower_W;
Huawei15=table(Time,E,4000*E,Q,spanMinutes,cStart,cEnd,Q==1,Q==2,Q==3, ...
    ~complete,review,resetReview,conflictReview,highPower,complete, ...
    'VariableNames',{'Time','pv_huawei_kWh','pv_huawei_W','QualityCode', ...
    'CounterSpan_min','CounterStart_kWh','CounterEnd_kWh','Direct', ...
    'ZeroCounterGap','Imputed','Unresolved','DSTReview','ResetReview', ...
    'CounterConflict','PowerReview','Complete'});

%% 5. Data quality, daily energy validation and energy accounting
qNames=["Unresolved";"Direct counter difference";"Unchanged counter gap";"Uniform short-gap allocation"];
qCounts=zeros(4,1); qEnergy=qCounts;
for k=0:3
    qCounts(k+1)=nnz(Q==k); qEnergy(k+1)=sum(E(Q==k),'omitnan');
end
qualityReport=table((0:3)',qNames,qCounts,qEnergy, ...
    'VariableNames',{'Code','Description','Intervals15min','KnownEnergy_kWh'});
edge=diff([false;~complete;false]); a=find(edge==1); b=find(edge==-1)-1;
gapReport=table(Time(a),Time(b)+minutes(15),15*(b-a+1), ...
    'VariableNames',{'StartUTC','EndUTC','MissingMinutes'});
gapReport.StartLocal=gapReport.StartUTC; gapReport.StartLocal.TimeZone=localZone;
gapReport.EndLocal=gapReport.EndUTC; gapReport.EndLocal.TimeZone=localZone;
% Daily consistency: compare first/last counter with reported daily yield.
% Both may derive from the same internal meter, so this is not independent validation.
rawLocal=t; rawLocal.TimeZone=localZone;
[G,days]=findgroups(dateshift(rawLocal,'start','day'));
dailyCounter=splitapply(@counterRange,counter,G);
dailyReported=splitapply(@lastFinite,daily,G);
rawDayReport=table(days,dailyCounter,dailyReported,dailyCounter-dailyReported, ...
    'VariableNames',{'LocalDay','CounterDifference_kWh','ReportedDaily_kWh','Difference_kWh'});
[G,days]=findgroups(dateshift(localTime,'start','day'));
dailyKnown=splitapply(@sumKnown,E,G);
dailyMissing=splitapply(@(v)nnz(~isfinite(v)),E,G);
[hasDay,di]=ismember(days,rawDayReport.LocalDay);
reported=nan(size(days)); reported(hasDay)=rawDayReport.ReportedDaily_kWh(di(hasDay));
% Automatic range can begin/end within a local day. Do not compare partial
% day totals with full-day reported yield. DST days have 92 or 100 quarters.
dailyGridCount=splitapply(@numel,E,G);
dailyExpected=seconds((days+caldays(1))-days)/900;
fullDay=dailyGridCount==dailyExpected & dailyMissing==0;
dailyDifference=dailyKnown-reported; dailyDifference(~fullDay)=NaN;
dailyReport=table(days,dailyKnown,dailyMissing,reported,dailyDifference, ...
    dailyGridCount,dailyExpected,fullDay,'VariableNames', ...
    {'LocalDay','KnownEnergy_kWh','Unresolved15min','ReportedDaily_kWh','Difference_kWh', ...
    'GridIntervals','ExpectedDayIntervals','FullDayComplete'});
known=sum(E,'omitnan'); balanceResidual=known-expectedKnown;
summary=table(height(raw),height(HuaweiRaw),height(raw)-height(HuaweiRaw), ...
    nnz(conflict),nnz(~isfinite(counter)),N,nnz(~complete),nnz(Q==3),nnz(Q==2), ...
    nnz(highPower),known,sum(E(Q==3),'omitnan'),expectedKnown,balanceResidual, ...
    'VariableNames',{'RawRowsFile','UniqueTimestamps','DuplicateRows','CounterConflicts', ...
    'MissingCounters','Expected15min','Unresolved15min','Imputed15min','ZeroGap15min', ...
    'PowerReview15min','ProcessedKnown_kWh','Imputed_kWh','AllocatedCounter_kWh','AccountingResidual_kWh'});
settings=struct('version','V4','sourceFiles',{sourceFiles},'localZone',localZone, ...
    'connection','AC-IN','intervalMinutes',15,'timeConvention','UTC interval start', ...
    'automaticTimeRange',automaticTimeRange,'startUTC',startUTC,'endUTC',endUTC,'startLocal',startLocal, ...
    'endLocal',endLocal,'maxPositiveGap_min',maxPositiveGap_min, ...
    'maxZeroGap_hours',maxZeroGap_hours,'maxZeroEndpointPower_W',maxZeroEndpointPower_W,'counterTol_kWh',counterTol_kWh, ...
    'maxACPower_W',maxACPower_W,'timestampConvention',"Startzeit interpreted as counter reading time", ...
    'missingPolicy','Unresolved intervals remain NaN; unchanged-counter and short-gap rules only');
% Monthly coverage uses local calendar boundaries, including 92/100-bin
% DST days. Partial boundary months and missing energy remain explicit.
[GM,monthsLocal]=findgroups(dateshift(localTime,'start','month'));
expectedMonth=seconds((monthsLocal+calmonths(1))-monthsLocal)/900;
availableMonth=splitapply(@numel,E,GM);
completeMonth=splitapply(@(v)nnz(isfinite(v)),E,GM);
knownMonth=splitapply(@sumKnown,E,GM);
Monthly=table(monthsLocal,expectedMonth,availableMonth,completeMonth, ...
    100*completeMonth./expectedMonth,completeMonth==expectedMonth,knownMonth, ...
    'VariableNames',{'PeriodStartLocal','ExpectedBins','AvailableBins','CompleteBins', ...
    'Coverage_pct','FullPeriod','KnownEnergy_kWh'});
metadata=settings;
ThesisMetrics=huaweiThesisMetrics(fileReport,qualityReport,summary,settings);
disp(summary); disp(qualityReport); disp(gapReport); disp(Monthly);
disp(ThesisMetrics(:,{'Key','Display','Unit','Context'}));
fprintf('Complete 15-minute intervals: %d / %d (%.4f%%)\n',nnz(complete),N,100*mean(complete));
assert(abs(balanceResidual)<1e-6*max(1,known),'Energy accounting failed.');
if any(~complete), warning('Unresolved quarters remain. Resolve or explicitly exclude these quarters before simulation.'); end
if any(highPower), warning('High average AC power; inspect PowerReview.'); end
if any(conflict), warning('Conflicting duplicate counters; inspect HuaweiRaw.'); end
if any(resetReview), warning('Counter decreases/reset detected; inspect allocation report.'); end
if all(~complete), warning('No usable data in selected period. Check monthly files or dates.'); end

%% 6. Diagnostic plots
if makePlots
    figures = gobjects(3,1);
    figures(1) = huaweiFigure('Huawei preprocessing overview');
    panels=tiledlayout(2,2,'TileSpacing','compact','Padding','compact');
    title(panels,'Huawei SUN2000: AC generation and data quality');
    nexttile; plot(localTime,Huawei15.pv_huawei_W/1000); grid on;
    ylabel('Average AC power [kW]'); title('15-minute generation');
    nexttile; h1=bar(days,dailyKnown); hold on;
    if any(~fullDay)
        h2=plot(days(~fullDay),dailyKnown(~fullDay),'rx','MarkerSize',5);
        legend([h1 h2],{'Known generation','Incomplete day'},'Location','best');
    else
        legend(h1,'Known generation','Location','best');
    end
    ylabel('Known energy [kWh/day]'); title('Daily generation'); grid on;
    nexttile; bar(categorical(qNames,qNames),qCounts); set(gca,'YScale','log'); grid on;
    ylabel('15-minute intervals'); title('Data quality (log scale)');
    nexttile; stairs(localTime,cumsum(fillmissing(E,'constant',0))); grid on;
    ylabel('Known energy [kWh]'); title('Cumulative energy (excludes gaps)');
    figures(2) = huaweiFigure('Huawei monthly generation');
    bar(monthsLocal,knownMonth); grid on; hold on;
    partial=completeMonth~=expectedMonth;
    if any(partial), plot(monthsLocal(partial),knownMonth(partial),'rx','MarkerSize',8); end
    ylabel('Known energy [kWh/month]'); title('Monthly AC-IN PV generation (red x: incomplete month)');
    figures(3) = huaweiFigure('Huawei daily energy validation');
    tiledlayout(2,1,'TileSpacing','compact');
    nexttile; plot(rawDayReport.LocalDay,rawDayReport.ReportedDaily_kWh,'.-'); hold on;
    plot(rawDayReport.LocalDay,rawDayReport.CounterDifference_kWh,'o'); grid on;
    ylabel('Daily energy [kWh]'); legend('Reported yield','Counter difference','Location','best');
    title('Internal consistency of source data');
    nexttile; plot(rawDayReport.LocalDay,rawDayReport.Difference_kWh,'.-'); grid on;
    ylabel('Difference [kWh]'); title('Daily counter difference minus reported yield');
end

%% 7. Export (MAT, CSV and Excel)
if writeFiles
    if ~isfolder(outFolder), mkdir(outFolder); end
    % Each row defines one report across the MAT, CSV and optional Excel outputs.
    reports = {
        'Huawei_15min.csv', 'Huawei15', '15min', 'Interval data', Huawei15;
        'Huawei_raw_merged.csv', 'HuaweiRaw', 'Raw counters', 'Merged observations', HuaweiRaw;
        'Huawei_Summary.csv', 'summary', 'Summary', 'Energy accounting', summary;
        'Huawei_Quality.csv', 'qualityReport', 'Quality', 'Quality codes', qualityReport;
        'Huawei_Unresolved.csv', 'gapReport', 'Unresolved gaps', 'Missing intervals', gapReport;
        'Huawei_Allocations.csv', 'allocationReport', 'Allocations', 'Counter span decisions', allocationReport;
        'Huawei_Daily.csv', 'dailyReport', 'Daily validation', 'Interval totals', dailyReport;
        'Huawei_RawDaily.csv', 'rawDayReport', 'Raw daily validation', 'Counter consistency', rawDayReport;
        'Huawei_SourceAudit.csv', 'fileReport', 'Source files', 'Input provenance', fileReport;
        'Huawei_Monthly.csv', 'Monthly', 'Monthly', 'Calendar coverage', Monthly;
        'Huawei_ThesisMetrics.csv', 'ThesisMetrics', 'Thesis metrics', 'Preprocessing results for the thesis', ThesisMetrics;
    };
    OutputIndex = cell2table(reports(:,1:4), ...
        'VariableNames',{'File','MATVariable','ExcelSheet','Category'});
    OutputIndex.Rows = cellfun(@height,reports(:,5));
    tables = reports(:,5);
    sheets = reports(:,3);
    save(fullfile(outFolder,'Huawei_preprocessed.mat'),'Huawei15','HuaweiRaw', ...
        'summary','qualityReport','fileReport','gapReport','allocationReport', ...
        'dailyReport','rawDayReport','Monthly','settings','metadata','cfg','raw','ThesisMetrics','OutputIndex','-v7');
    for j=1:numel(tables)
        T=tables{j};
        for k=1:width(T)
            v=T.Properties.VariableNames{k};
            if isdatetime(T.(v)), T.(v).Format='yyyy-MM-dd''T''HH:mm:ssXXX'; end
        end
        writetable(T,fullfile(outFolder,reports{j,1}));
    end
    writetable(OutputIndex,fullfile(outFolder,'Huawei_Output_Index.csv'));
    if writeExcel
        excelFile=fullfile(outFolder,'Huawei_preprocessed.xlsx');
        tempFile=[tempname(outFolder) '.xlsx'];
        try
            for j=1:numel(tables)
                T=tables{j};
                if j<=2, T.Properties.VariableNames{find(strcmp(T.Properties.VariableNames,'Time'),1)}='TimeUTC'; end
                for k=1:width(T)
                    v=T.Properties.VariableNames{k};
                    if isdatetime(T.(v))
                        x=T.(v); x.TimeZone=''; x.Format='yyyy-MM-dd HH:mm:ss'; T.(v)=x;
                    end
                end
                writetable(T,tempFile,'Sheet',sheets{j});
            end
            [ok,msg]=movefile(tempFile,excelFile,'f'); assert(ok,'Excel export: %s',msg);
        catch ME
            if isfile(tempFile), delete(tempFile); end
            rethrow(ME);
        end
    end
    if makePlots
        for k = 1:numel(figures)
            fig = figures(k);
            set(findall(fig,'Type','legend'),'FontSize',9);
            stem = regexprep(fig.Name,'[^a-zA-Z0-9]+','_');
            drawnow;
            savefig(fig,fullfile(outFolder,[stem '.fig']));
            exportgraphics(fig,fullfile(outFolder,[stem '.png']),'Resolution',200);
        end
    end
    fprintf('Results saved to %s\n',outFolder);
    if cfg.writeThesisResults
        publishThesisResults(ThesisMetrics,fullfile(projectFolder,cfg.thesisResultsFolder));
    end
end

%% Local functions
function fig = huaweiFigure(name)
fig = figure('Name',name,'Color','w','Units','pixels','Position',[40 40 1600 900]);
end

function sourceFiles=selectHuaweiFiles(projectFolder,cfg,zone)
root=fullfile(projectFolder,'#Data_Input','Huawei');
desktop=usejava('desktop');
if desktop && (cfg.selectFilesAgain || ~isfolder(root))
    startFolder=projectFolder;
    if isfolder(root), startFolder=root; end
    root=uigetdir(startFolder,'Select the folder containing the monthly Huawei workbooks');
    if isequal(root,0), sourceFiles={}; return; end
end
assert(isfolder(root),'Missing Huawei input folder: %s',root);
listing=dir(fullfile(root,'*.xlsx'));
names=string({listing(~[listing.isdir]).name});
names=sort(names(~isnat(workbookMonths(names,zone))));
if ~cfg.selectWorkbooksIndividually && ~isempty(names)
    sourceFiles=cellstr(fullfile(root,names));
    return
end
if ~desktop
    if cfg.selectWorkbooksIndividually
        error('Selecting individual workbooks requires MATLAB Desktop. Set cfg.selectWorkbooksIndividually=false for automatic selection.');
    end
    error('Expected Huawei - Sun2000 - YYYY-MM.xlsx monthly exports in %s.',root);
end
[names,folder]=uigetfile('*.xlsx','Select monthly Huawei workbooks for one inverter', ...
    fullfile(root,'*.xlsx'),'MultiSelect','on');
if isequal(names,0), sourceFiles={}; return; end
names=string(names);
assert(~any(startsWith(names,'~$')),'Excel temporary file selected.');
sourceFiles=cellstr(fullfile(folder,sort(names)));
end

function months=workbookMonths(names,zone)
% Only the standard monthly filenames have an unambiguous workbook label.
months=NaT(numel(names),1,'TimeZone',zone);
pattern='(?i)^Huawei - Sun2000 - ([0-9]{4})-(0[1-9]|1[0-2])\.xlsx$';
for k=1:numel(names)
    parts=regexp(char(names(k)),pattern,'tokens','once');
    if ~isempty(parts)
        months(k)=datetime(str2double(parts{1}),str2double(parts{2}),1,'TimeZone',zone);
    end
end
end

function T=huaweiThesisMetrics(files,quality,summary,settings)
% Workbook quantities refer to the full input selection. Interval counts
% and their percentage denominator refer to the actual preprocessing grid.
T=table('Size',[0 5],'VariableTypes',{'string','double','string','string','string'}, ...
    'VariableNames',{'Key','Value','Unit','Display','Context'});
add("WorkbookCount",height(files),"workbooks","%d","Selected monthly exports");
add("RawRows",summary.RawRowsFile,"rows","%d","Timestamped input records before duplicate merging");
months=files.WorkbookMonth;
labelled=~any(isnat(months));
add("WorkbookLabelsKnown",double(labelled),"flag","%d","All selected filenames contain a recognised month");
first=NaT('TimeZone',settings.localZone); last=first;
if labelled, first=min(months); last=max(months); end
addMonth("FirstWorkbookMonth",first);
addMonth("LastWorkbookMonth",last);

total=summary.Expected15min;
prefix=["Unresolved","Direct","ZeroGap","Uniform"];
assert(sum(quality.Intervals15min)==total,'Huawei quality counts must cover the preprocessing grid.');
for k=1:height(quality)
    key=prefix(quality.Code(k)+1);
    count=quality.Intervals15min(k);
    add(key+"Quarters",count,"quarters","%d",quality.Description(k));
    add(key+"Share",100*count/total,"percent","%.2f",quality.Description(k));
end
add("TotalQuarters",total,"quarters","%d","Expected quarter-hours on the preprocessing grid");
add("TotalShare",100*sum(quality.Intervals15min)/total,"percent","%.2f","All quality classes");
add("ResolvedQuarters",total-summary.Unresolved15min,"quarters","%d","Quarter-hours with an energy value");
scope="selected Huawei preprocessing period";
if settings.automaticTimeRange, scope="full Huawei preprocessing period"; end
add("PeriodScope",double(settings.automaticTimeRange),"flag","%d",scope);
add("MaxZeroGapHours",settings.maxZeroGap_hours,"h","%g","Maximum unchanged-counter span");
add("MaxEndpointPowerW",settings.maxZeroEndpointPower_W,"W","%g","Maximum absolute power at each endpoint");
add("MaxUniformGapMinutes",settings.maxPositiveGap_min,"min","%g","Maximum span for uniform allocation");
stamps=[settings.startUTC;settings.endUTC;datetime('now','TimeZone','UTC')];
stamps.Format='yyyy-MM-dd''T''HH:mm:ss''Z''';
T.PeriodStartUTC=repmat(string(stamps(1)),height(T),1);
T.PeriodEndUTCExclusive=repmat(string(stamps(2)),height(T),1);
T.GeneratedUTC=repmat(string(stamps(3)),height(T),1);

    function addMonth(key,t)
        rendered="n/a";
        if ~isnat(t), rendered=string(t,"MMMM yyyy","en_US"); end
        add(key,posixtime(t),"epoch seconds","%.0f",rendered);
    end

    function add(key,value,unit,fmt,context)
        displayText="NA";
        if isfinite(value)
            displayText=string(sprintf(fmt,value));
            if unit=="percent" && value>0 && value<0.01, displayText="<0.01"; end
        end
        T(end+1,:)={key,value,unit,displayText,context};
    end
end

function publishThesisResults(metrics,folder)
    if ~isfolder(folder), mkdir(folder); end
    destination=fullfile(folder,'Huawei_preprocessing.csv');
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

function y=sumKnown(v)
if any(isfinite(v)), y=sum(v,'omitnan'); else, y=NaN; end
end

function s=cellText(C)
s=strings(size(C)); s(:)=missing;
for k=1:numel(C)
    x=C{k};
    if ischar(x) || (isstring(x) && isscalar(x))
        s(k)=string(x);
    elseif isdatetime(x) && isscalar(x) && ~isnat(x)
        x.Format='yyyy-MM-dd HH:mm:ss'; s(k)=string(x);
    end
end
end

function y=numericColumn(C)
% Accept numeric Excel cells and German-formatted text (e.g. 1.234,56).
y=nan(size(C));
for k=1:numel(C)
    x=C{k};
    if isnumeric(x) && isscalar(x)
        y(k)=double(x);
    elseif ischar(x) || (isstring(x) && isscalar(x))
        s=strip(string(x));
        if ismissing(s), continue; end
        s=erase(s,[" ",string(char(160))]);
        if contains(s,','), s=replace(erase(s,'.'),',','.'); end
        y(k)=str2double(s); % N/A, '-' and empty strings remain NaN
    end
end
end

function [utc,review]=parseHuaweiTime(s,zone)
% FusionSolar uses local wall-clock strings, optionally suffixed with DST.
% Austria has UTC+1 (standard) / UTC+2 (DST) in the studied period.
% Evaluate both candidates and validate by round-trip through the IANA zone.
s=strip(s); suffix=endsWith(upper(s),' DST');
s=regexprep(s,'(?i)\s+DST$','');
wall=datetime(s,'InputFormat','yyyy-MM-dd HH:mm:ss','TimeZone','UTC');
assert(~any(isnat(wall)),'Unparseable Huawei Startzeit.');
c1=wall-hours(1); c2=wall-hours(2);
a=c1; a.TimeZone=zone; a.TimeZone='';
b=c2; b.TimeZone=zone; b.TimeZone='';
w=wall; w.TimeZone='';
ok1=a==w; ok2=b==w;
assert(all(ok1|ok2),'Invalid local timestamp (possibly nonexistent spring DST hour).');
assert(~any(suffix & ~ok2),'DST suffix contradicts Europe/Vienna time.');
choose2=ok2 & (~ok1 | suffix); % unmarked ambiguous clock uses standard time
utc=c1; utc(choose2)=c2(choose2);
review=ok1 & ok2; % ambiguous fall-back labels explicitly flagged
end

function d=counterRange(v)
v=v(isfinite(v));
if isempty(v), d=NaN; else, d=v(end)-v(1); end
end

function d=lastFinite(v)
v=v(isfinite(v));
if isempty(v), d=NaN; else, d=v(end); end
end
