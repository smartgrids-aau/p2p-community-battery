%% Preparation of neighbour household, heat-pump and home-charging profiles
% Purpose      Build the source-year profile libraries for the simulated neighbours.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (V6)
%
% Run          Place in V6/Neighbour_Profile_Preprocessing and run this file.
%              It reads the extracted datasets directly. It also works one
%              level below V6 in the existing Community_Load_Modelling folder.
%              Section 1 selects the project, reporting year and CSV exports.
% Input        #Data_Input/Load_Profiles/WPuQ/YYYY_data_15min.hdf5 (or .h5;
%              year subfolders allowed). Under the same Load_Profiles folder,
%              CINES-REC-CITY contains the original
%              buildings, bevs, hp_hyst and hp_var folders.
% Output       Community_Load_Modelling/community_load_results/libraries:
%              Household_profiles.mat, HeatPump_profiles.mat and
%              ElectricVehicle_profiles.mat with Profiles, Catalog and audits.
%              thesis_results/Neighbour_profile_preprocessing.csv contains
%              the Chapter 3 counts (LaTeX dataset name NeighbourProfiles).
% Conventions  Retain source years, UTC interval starts, mean active power in W
%              and energy in kWh per quarter-hour. Positive values denote demand.
% Quality      Accept complete, nonnegative annual profiles with positive energy.
%              Preserve household, technology, source year and file identifiers.
% Sources      Schlemminger et al., WPuQ v2.0, doi:10.5281/zenodo.5642902.
%              Surmann et al., CINES-REC-CITY, doi:10.24406/fordatis/408.
% AI support   AI tools assisted with code consolidation and documentation.
clearvars; clc; close all;

%% 1. Configure inputs and outputs
cfg.selectProjectFolder = false;
cfg.reportSourceYear = 2019;           % WPuQ year for the thesis count only
cfg.includeEstimatedPVHouseholds = false;
cfg.acceptVariableHPTimestampMismatch = false;
cfg.intervalMinutes = 15;
cfg.localTimeZone = 'Europe/Vienna';   % monthly and typical-day diagnostics
cfg.sources = ["WPuQ","CINES-REC-CITY"];
cfg.writeCSV = true;                   % detailed quality reports
cfg.writeThesisResults = true;
scriptFolder = fileparts(mfilename('fullpath'));
assert(~isempty(scriptFolder),'Save the script under the V6 project first.');
project = fileparts(scriptFolder);
if cfg.selectProjectFolder
    project = uigetdir(project,'Select the V6 project folder');
    if isequal(project,0), return; end
end
inputFolder = fullfile(project,'#Data_Input','Load_Profiles');
outputFolder = fullfile(project,'Community_Load_Modelling','community_load_results','libraries');

%% 2. Read the published data and standardise units and timestamps
wpuq = readWPuQ(fullfile(inputFolder,'WPuQ'),cfg);
cines = readCINES(fullfile(inputFolder,'CINES-REC-CITY'),cfg);
allProfiles = harmonizeMetadata([wpuq(:);cines(:)]);
clear wpuq cines
catalog = struct2table(vertcat(allProfiles.Metadata));
assert(numel(unique(catalog.ProfileID))==height(catalog),'Duplicate source profile IDs.');

%% 3. Check annual coverage and link technologies to the original households
households = prepareHouseholds(allProfiles,catalog,cfg);
heatPumps = prepareHeatPumps(allProfiles,catalog,households,cfg);
vehicles = prepareVehicles(allProfiles,catalog,households,cfg);
clear allProfiles catalog

%% 4. Count profiles eligible for the neighbour model and publish the libraries
% The full technology catalogs also include profiles used in source audits.
% A sampleable WPuQ house needs a reciprocal heat-pump link in its own year.
h = households.Catalog;
p = heatPumps.Catalog;
[found,loc] = ismember(h.MatchedHeatPumpProfileID,p.ProfileID);
paired = false(height(h),1);
rows = find(found & h.HasMatchedHeatPump & h.Dataset=="WPuQ" & h.BuildingType=="SingleFamily");
paired(rows) = p.DefaultSingleFamilyEligible(loc(rows)) & ...
    p.MatchedHouseholdProfileID(loc(rows))==h.ProfileID(rows) & ...
    p.SourceYear(loc(rows))==h.SourceYear(rows);
years = unique(h.SourceYear(h.Dataset=="WPuQ"));
counts = zeros(size(years));
for j = 1:numel(years)
    ids = h.PhysicalHouseholdID(paired & h.SourceYear==years(j));
    assert(numel(ids)==numel(unique(ids)),'Duplicate paired house within a source year.');
    counts(j) = numel(ids);
end
PairCounts = table(years,counts,'VariableNames',{'SourceYear','PairedHouses'});
EVCount = nnz(vehicles.Catalog.Dataset=="CINES-REC-CITY" & vehicles.Catalog.LibraryCategory=="HomeCharging");
disp(PairCounts);
fprintf('CINES home-charging profiles in the pool: %d\n',EVCount);
if ~ismember(cfg.reportSourceYear,years)
    warning('No accepted WPuQ household profiles for reporting year %d.',cfg.reportSourceYear);
end
thesisFolder = fullfile(project,'thesis_results');
reportPairs = nnz(paired & h.SourceYear==cfg.reportSourceYear);
publishLibraries(outputFolder,{households,heatPumps,vehicles},PairCounts, ...
    thesisFolder,reportPairs,EVCount,cfg);
fprintf('Neighbour profile libraries saved in %s\n',outputFolder);

%% Local functions
function Profiles = readWPuQ(inputFolder,cfg)
    assert(isfolder(inputFolder),'WPuQ input folder not found: %s',inputFolder);
    files = [dir(fullfile(inputFolder,'**','*_data_15min.hdf5')); ...
        dir(fullfile(inputFolder,'**','*_data_15min.h5'))];
    assert(~isempty(files),'No YYYY_data_15min.hdf5 files found.');
    sourceYears = nan(numel(files),1);
    for f = 1:numel(files)
        token = regexp(files(f).name, ...
            '^(\d{4})_data_15min\.(hdf5|h5)$','tokens','once');
        assert(~isempty(token),'Unexpected file name: %s',files(f).name);
        sourceYears(f) = str2double(token{1});
    end
    assert(numel(unique(sourceYears)) == numel(sourceYears), ...
        'More than one input file for the same year. Remove duplicates.');
    [sourceYears,order] = sort(sourceYears);
    files = files(order);
    fprintf('WPuQ source years: %s\n',mat2str(sourceYears'));

    % Read the household and heat-pump channels separately.
    % The common exchange interface is a struct array, one record per
    % technology / source household / source year. Metadata is a scalar struct.
    Profiles = struct('Time',{},'Power_W',{},'Energy_kWh',{}, ...
        'RawPower_W',{},'Metadata',{});
    for f = 1:numel(files)
        file = fullfile(files(f).folder,files(f).name);
        y = sourceYears(f);
        startUTC = datetime(y,1,1,'TimeZone','UTC');
        endUTC = datetime(y+1,1,1,'TimeZone','UTC');
        Time = (startUTC:minutes(cfg.intervalMinutes): ...
            endUTC-minutes(cfg.intervalMinutes))';
        expectedIndex = posixtime(Time);
        root = h5info(file);
        groups = findLoadGroups(root);
        assert(~isempty(groups),'No individual load groups in %s',file);
        fprintf('\n%d: %d household / heat pump groups\n',y,numel(groups));
        for g = 1:numel(groups)
            group = groups{g};
            p = readProfile(file,files(f).name,group,y, ...
                Time,expectedIndex,cfg);
            Profiles(end+1,1) = p; %#ok<SAGROW>
            fprintf('  %-35s valid %6.2f %% | known %9.2f kWh\n', ...
                char(p.Metadata.ProfileID),p.Metadata.Coverage_pct, ...
                p.Metadata.KnownEnergy_kWh);
        end
    end
    assert(~isempty(Profiles),'No profiles were imported.');
    Catalog = struct2table(vertcat(Profiles.Metadata));
    assert(numel(unique(Catalog.ProfileID)) == height(Catalog), ...
        'Profile identifiers are not unique.');
end

function Profiles = readCINES(inputFolder,cfg)
    assert(isfolder(inputFolder),'CINES-REC-CITY input folder not found: %s',inputFolder);
    buildings = dir(fullfile(inputFolder,'buildings','building_*.csv'));
    assert(~isempty(buildings),'No CINES building files found.');
    Profiles = struct('Time',{},'Power_W',{},'Energy_kWh',{}, ...
        'RawPower_W',{},'Metadata',{});

    % Household demand
    for f = 1:numel(buildings)
        name = buildings(f).name;
        bid = buildingNumber(name);
        file = fullfile(buildings(f).folder,name);
        [T,Time,a] = readLoadCSV(file,"buildings/"+string(name),cfg);
        assert(a.MismatchRows==0,'Unexpected building timestamp mismatch: %s',name);
        names = string(T.Properties.VariableNames);
        assert(all(ismember(["total","unixtimestamp"],names)), ...
            'Missing total or timestamp: %s',name);
        hhNames = names(2:end);
        hhNames = hhNames(~ismember(hhNames,["total","unixtimestamp"]));
        assert(~isempty(hhNames),'No household columns: %s',name);
        total = numericColumn(T,"total");
        parts = zeros(height(T),numel(hhNames));
        buildingID = "CINES_B"+string(bid);
        for k = 1:numel(hhNames)
            column = hhNames(k);
            tok = regexp(char(column),'^(\d+)_(.+)_(\d+)$','tokens','once');
            assert(~isempty(tok),'Unexpected apartment header: %s',column);
            apartment = str2double(tok{1});
            hhType = string(tok{2});
            nPeople = str2double(tok{3});
            parts(:,k) = numericColumn(T,column);
            m = commonMetadata(a,"Household",buildingID, ...
                "buildings/"+string(name),column,cfg);
            m.PhysicalHouseholdID = apartmentID(bid,apartment);
            m.LinkedHouseholdID = yearID(m.SourceYear,m.PhysicalHouseholdID);
            m.ProfileID = m.LinkedHouseholdID+"_Household";
            m.HouseholdType = hhType;
            m.NumberOfInhabitants = nPeople;
            m.SelectionScope = "Apartment";
            m.ApartmentNumber = apartment;
            p = makeProfile(Time,parts(:,k),m,cfg);
            Profiles(end+1,1) = p; %#ok<SAGROW>
        end
        err = abs(sum(parts,2)-total);
        valid = isfinite(err);
        maxError = NaN;
        if any(valid), maxError = max(err(valid)); end
        passed = all(valid) && maxError < 1e-8;
        assert(passed,'Apartment sum does not reproduce building total: %s',name);
        fprintf('%s: %d apartments, total %.2f kWh\n', ...
            char(buildingID),numel(hhNames),sum(total)/4);
    end

    % Electric vehicle home charging
    % Only the uncontrolled baseline file is imported as demand. Flexibility
    % and trip information files remain available in the raw input directory.
    files = dir(fullfile(inputFolder,'bevs','*.csv'));
    for f = 1:numel(files)
        name = files(f).name;
        if endsWith(name,'_flex.csv') || endsWith(name,'_trip_information.csv')
            continue;
        end
        tok = regexp(name,'^(\d+)_(\d+)_(.+)\.csv$','tokens','once');
        assert(~isempty(tok),'Unexpected EV filename: %s',name);
        bid = str2double(tok{1}); apartment = str2double(tok{2});
        hhType = string(tok{3});
        file = fullfile(files(f).folder,name);
        [T,Time,a] = readLoadCSV(file,"bevs/"+string(name),cfg);
        assert(a.MismatchRows==0,'Unexpected EV timestamp mismatch: %s',name);
        home = numericColumn(T,"home");
        work = numericColumn(T,"work");
        assert(all(isfinite(work) & work>=0),'Invalid workplace power: %s',name);
        m = commonMetadata(a,"ElectricVehicle","CINES_B"+string(bid), ...
            "bevs/"+string(name),"home",cfg);
        m.PhysicalHouseholdID = apartmentID(bid,apartment);
        m.LinkedHouseholdID = yearID(m.SourceYear,m.PhysicalHouseholdID);
        m.ProfileID = m.LinkedHouseholdID+"_ElectricVehicle";
        m.HouseholdType = hhType;
        m.ApartmentNumber = apartment;
        m.SelectionScope = "Apartment";
        m.WorkChargingEnergy_kWh = sum(work)*cfg.intervalMinutes/60;
        m.ChargingLocation = "Home";
        % Link to the corresponding apartment, including occupancy metadata.
        hh = find(arrayfun(@(p) p.Metadata.ProfileID == ...
            m.LinkedHouseholdID+"_Household",Profiles));
        assert(numel(hh)==1,'EV has no unique linked apartment: %s',name);
        assert(Profiles(hh).Metadata.HouseholdType==hhType, ...
            'EV / household type mismatch: %s',name);
        assert(isequal(Profiles(hh).Time,Time),'EV / household grid mismatch.');
        m.NumberOfInhabitants = Profiles(hh).Metadata.NumberOfInhabitants;
        p = makeProfile(Time,home,m,cfg);
        Profiles(end+1,1) = p; %#ok<SAGROW>
        fprintf('%s: home %.2f kWh, work %.2f kWh\n',char(m.ProfileID), ...
            p.Metadata.KnownEnergy_kWh,m.WorkChargingEnergy_kWh);
    end
    assert(any(arrayfun(@(p) p.Metadata.Technology=="ElectricVehicle",Profiles)), ...
        'No baseline EV files found in %s.',fullfile(inputFolder,'bevs'));

    % Building-level heat pumps
    % hp_hyst and hp_var are alternatives for the SAME building, not additive.
    % A complete building HP profile must never be attached to one apartment.
    for folder = ["hp_hyst","hp_var"]
        files = dir(fullfile(inputFolder,char(folder),'building_*.csv'));
        assert(~isempty(files),'No heat pump files in %s.',char(folder));
        for f = 1:numel(files)
            name = files(f).name;
            bid = buildingNumber(name);
            file = fullfile(files(f).folder,name);
            relative = folder+"/"+string(name);
            [T,Time,a] = readLoadCSV(file,relative,cfg);
            if folder=="hp_hyst"
                variant = "Hysteresis";
                assert(a.MismatchRows==0,'Unexpected hysteresis timestamp mismatch.');
            else
                variant = "VariableSpeed";
            end
            buildingID = "CINES_B"+string(bid);
            hh = find(arrayfun(@(p) p.Metadata.BuildingID==buildingID & ...
                p.Metadata.Technology=="Household",Profiles));
            assert(~isempty(hh),'No linked apartments for %s.',char(buildingID));
            assert(isequal(Profiles(hh(1)).Time,Time),'HP / building grid mismatch.');
            m = commonMetadata(a,"HeatPump",buildingID,relative, ...
                "p_electric_heat_pump",cfg);
            m.ProfileID = yearID(m.SourceYear,buildingID)+"_HeatPump_"+variant;
            m.LinkedHouseholdID = "";
            m.PhysicalHouseholdID = "";
            m.SelectionScope = "WholeBuilding";
            m.HeatPumpVariant = variant;
            m.NumberOfApartments = numel(hh);
            m.NumberOfInhabitants = sum(arrayfun(@(p) ...
                p.Metadata.NumberOfInhabitants,Profiles(hh)));
            p = makeProfile(Time,numericColumn(T,"p_electric_heat_pump"),m,cfg);
            Profiles(end+1,1) = p; %#ok<SAGROW>

            fprintf('%s: %.2f kWh | timestamp mismatches %d\n', ...
                char(m.ProfileID),p.Metadata.KnownEnergy_kWh,a.MismatchRows);
        end
    end
end

function L = prepareHouseholds(All,A,cfg)
    isHouse = A.Technology=="Household";
    use = isHouse & A.AnnualEligible;
    if ~cfg.includeEstimatedPVHouseholds
        use = use & ~A.EstimatedBaseDemand;
    end
    SelectionAudit = A(isHouse,{'ProfileID','Dataset','SourceYear', ...
        'PhysicalHouseholdID','Coverage_pct','CompleteYear','AnnualEligible'});
    SelectionAudit.Selected = use(isHouse);
    reason = repmat("Selected",height(A),1);
    reason(~A.AnnualEligible) = "Importer ineligible";
    reason(A.EstimatedBaseDemand & ~cfg.includeEstimatedPVHouseholds) = ...
        "Estimated PV household excluded";
    SelectionAudit.Reason = reason(isHouse);
    Profiles = All(use);
    assert(~isempty(Profiles),'No eligible household profiles.');

    % Original links are availability flags, not simulated ownership flags.
    for k = 1:numel(Profiles)
        p = Profiles(k);
        m = p.Metadata;
        same = A.Dataset==m.Dataset & A.LinkedHouseholdID==m.LinkedHouseholdID;
        hp = find(same & A.Technology=="HeatPump" & A.AnnualEligible & ...
            A.SelectionScope~="WholeBuilding");
        ev = find(same & A.Technology=="ElectricVehicle" & A.AnnualEligible);
        assert(numel(hp)<=1 && numel(ev)<=1, ...
            'Ambiguous linked technology profiles: %s',m.ProfileID);
        m.MatchedHeatPumpProfileID = "";
        m.MatchedElectricVehicleProfileID = "";
        if ~isempty(hp), m.MatchedHeatPumpProfileID = A.ProfileID(hp); end
        if ~isempty(ev), m.MatchedElectricVehicleProfileID = A.ProfileID(ev); end
        m.HasMatchedHeatPump = ~isempty(hp);
        m.HasMatchedElectricVehicle = ~isempty(ev);
        m.PeakPower_W = max(p.Power_W);
        m.MeanPower_W = mean(p.Power_W);
        m.PeakToMeanRatio = m.PeakPower_W/m.MeanPower_W;
        Profiles(k).Metadata = m;
    end
    Catalog = struct2table(vertcat(Profiles.Metadata));
    [Catalog,order] = sortrows(Catalog,{'Dataset','SourceYear','ProfileID'});
    Profiles = Profiles(order);

    L = describeProfiles(Profiles,Catalog,SelectionAudit,"Household",cfg);
    Summary = table;
    for source = unique(Catalog.Dataset,'stable')'
        for y = unique(Catalog.SourceYear(Catalog.Dataset==source))'
            use = Catalog.Dataset==source & Catalog.SourceYear==y;
            Summary = [Summary; householdSummary(Catalog(use,:),source,y)]; %#ok<AGROW>
        end
        use = Catalog.Dataset==source;
        Summary = [Summary; householdSummary(Catalog(use,:),source,NaN)]; %#ok<AGROW>
    end
    L.Summary = Summary;
end

function L = prepareHeatPumps(All,A,H,cfg)
    HC = H.Catalog;
    isHP = A.Technology=="HeatPump";
    use = isHP & A.AnnualEligible;
    SelectionAudit = A(isHP,{'ProfileID','Dataset','SourceYear', ...
        'SelectionScope','Coverage_pct','CompleteYear','AnnualEligible'});
    SelectionAudit.Selected = use(isHP);
    SelectionAudit.Reason = repmat("Importer ineligible",height(SelectionAudit),1);
    SelectionAudit.Reason(SelectionAudit.Selected) = "Selected";
    Profiles = All(use);
    assert(~isempty(Profiles),'No eligible heat pump profiles.');

    % A whole-building HP is never assigned to one apartment.
    % Matched links refer to the accepted household library, not raw data.
    LinkAudit = table('Size',[0 4], ...
        'VariableTypes',{'string','string','string','logical'}, ...
        'VariableNames',{'HeatPumpProfileID','HouseholdProfileID', ...
        'SelectionScope','TimeGridMatches'});
    for k = 1:numel(Profiles)
        p = Profiles(k);
        m = p.Metadata;
        m.MatchedHouseholdProfileID = "";
        m.HasMatchedHousehold = false;
        m.LinkedApartmentCount = 0;
        m.HasCompleteBuildingLink = false;
        m.DefaultSingleFamilyEligible = false;
        m.MeanPower_W = mean(p.Power_W);
        m.PeakPower_W = max(p.Power_W);
        m.PeakToMeanRatio = m.PeakPower_W/m.MeanPower_W;
        m.EnergyPerArea_kWh_m2 = NaN;
        if isfinite(m.LivingArea_m2) && m.LivingArea_m2>0
            m.EnergyPerArea_kWh_m2 = m.AnnualEnergy_kWh/m.LivingArea_m2;
        end
        same = HC.Dataset==m.Dataset & HC.SourceYear==m.SourceYear;
        if m.SelectionScope=="SingleFamily"
            idx = find(same & HC.LinkedHouseholdID==m.LinkedHouseholdID & ...
                HC.BuildingType=="SingleFamily" & ...
                strlength(string(m.LinkedHouseholdID))>0);
            assert(numel(idx)<=1,'Ambiguous household link: %s',m.ProfileID);
            if ~isempty(idx)
                assert(isequal(p.Time(:),H.Profiles(idx).Time(:)), ...
                    'Heat pump / household time grid mismatch: %s',m.ProfileID);
                assert(HC.MatchedHeatPumpProfileID(idx)==m.ProfileID, ...
                    'Household library link differs. Rebuild household library.');
                m.MatchedHouseholdProfileID = HC.ProfileID(idx);
                m.HasMatchedHousehold = true;
                m.DefaultSingleFamilyEligible = true;
            end
            m.LibraryCategory = "SingleFamilyUnmatched";
            if m.HasMatchedHousehold
                m.LibraryCategory = "SingleFamilyMatched";
            end
        elseif m.SelectionScope=="WholeBuilding"
            idx = find(same & HC.BuildingID==m.BuildingID & ...
                HC.SelectionScope=="Apartment");
            m.LinkedApartmentCount = numel(idx);
            m.HasCompleteBuildingLink = isfinite(m.NumberOfApartments) && ...
                m.NumberOfApartments>0 && numel(idx)==m.NumberOfApartments;
            m.LibraryCategory = "WholeBuilding";
        else
            idx = [];
            m.LibraryCategory = "OtherScope";
        end
        for j = idx(:)'
            sameTime = isequal(p.Time(:),H.Profiles(j).Time(:));
            assert(sameTime,'Linked time grid mismatch: %s',m.ProfileID);
            LinkAudit = [LinkAudit; table(m.ProfileID,HC.ProfileID(j), ...
                m.SelectionScope,sameTime,'VariableNames', ...
                LinkAudit.Properties.VariableNames)]; %#ok<AGROW>
        end
        Profiles(k).Metadata = m;
    end
    Catalog = struct2table(vertcat(Profiles.Metadata));
    [Catalog,order] = sortrows(Catalog,{'Dataset','SourceYear','ProfileID'});
    Profiles = Profiles(order);
    % Verify that every existing matched household is represented in the library.
    expectedIDs = HC.MatchedHeatPumpProfileID(HC.HasMatchedHeatPump & ...
        ismember(HC.Dataset,cfg.sources));
    assert(all(ismember(expectedIDs,Catalog.ProfileID)), ...
        'Missing matched heat pump. Rebuild household and heat pump libraries.');

    L = describeProfiles(Profiles,Catalog,SelectionAudit,"HeatPump",cfg);
    L.metadata.SelectionPolicy = "Default matched single-family; whole-building separate";
    L.LinkAudit = LinkAudit;
    Summary = table;
    for category = unique(Catalog.LibraryCategory,'stable')'
        sel = Catalog.LibraryCategory==category;
        for source = unique(Catalog.Dataset(sel),'stable')'
            use = sel & Catalog.Dataset==source;
            for y = unique(Catalog.SourceYear(use))'
                Summary = [Summary; heatPumpSummary(Catalog(use & ...
                    Catalog.SourceYear==y,:),source,category,y)]; %#ok<AGROW>
            end
            Summary = [Summary; heatPumpSummary(Catalog(use,:), ...
                source,category,NaN)]; %#ok<AGROW>
        end
    end
    L.Summary = Summary;
end

function L = prepareVehicles(All,A,H,cfg)
    HC = H.Catalog;
    isEV = A.Technology=="ElectricVehicle";
    use = isEV & A.AnnualEligible & A.ChargingLocation=="Home";
    SelectionAudit = A(isEV,{'ProfileID','Dataset','SourceYear', ...
        'ChargingLocation','Coverage_pct','CompleteYear','AnnualEligible'});
    SelectionAudit.Selected = use(isEV);
    reason = repmat("Selected",height(A),1);
    reason(~A.AnnualEligible) = "Importer ineligible";
    reason(A.ChargingLocation~="Home") = "Not home charging";
    SelectionAudit.Reason = reason(isEV);
    Profiles = All(use);
    assert(~isempty(Profiles),'No eligible home charging profiles.');

    LinkAudit = table('Size',[0 4], ...
        'VariableTypes',{'string','string','logical','logical'}, ...
        'VariableNames',{'ElectricVehicleProfileID','HouseholdProfileID', ...
        'TimeGridMatches','MetadataMatches'});
    for k = 1:numel(Profiles)
        p = Profiles(k);
        m = p.Metadata;
        power = p.Power_W(:);
        t = p.Time(:);
        assert(all(isfinite(power) & power>=0) && sum(power)>0, ...
            'Invalid home charging profile: %s',m.ProfileID);
        m.MatchedHouseholdProfileID = "";
        m.HasMatchedHousehold = false;
        % Original household metadata is provenance, not target eligibility.
        m.LibraryCategory = "HomeCharging";
        idx = find(HC.Dataset==m.Dataset & HC.SourceYear==m.SourceYear & ...
            HC.LinkedHouseholdID==m.LinkedHouseholdID & ...
            strlength(string(m.LinkedHouseholdID))>0);
        assert(numel(idx)<=1,'Ambiguous EV household link: %s',m.ProfileID);
        if ~isempty(idx)
            sameTime = isequal(t,H.Profiles(idx).Time(:));
            sameMeta = HC.HouseholdType(idx)==m.HouseholdType && ...
                isequaln(HC.NumberOfInhabitants(idx),m.NumberOfInhabitants);
            assert(sameTime && sameMeta,'EV household mismatch: %s',m.ProfileID);
            assert(HC.MatchedElectricVehicleProfileID(idx)==m.ProfileID, ...
                'Household library link differs. Rebuild household library.');
            m.MatchedHouseholdProfileID = HC.ProfileID(idx);
            m.HasMatchedHousehold = true;
            row = table(m.ProfileID,HC.ProfileID(idx),sameTime,sameMeta, ...
                'VariableNames',LinkAudit.Properties.VariableNames);
            LinkAudit = [LinkAudit;row]; %#ok<AGROW>
        end
        % Active quarter-hours, not exact plug-in duration or trip counts.
        active = power>0;
        m.ActiveIntervals = nnz(active);
        m.ActiveFraction_pct = 100*mean(active);
        m.ActiveIntervalHours = nnz(active)*cfg.intervalMinutes/60;
        m.MeanPower_W = mean(power);
        m.MeanActivePower_W = mean(power(active));
        m.PeakPower_W = max(power);
        m.PeakToMeanRatio = m.PeakPower_W/m.MeanPower_W;
        m.FullPowerEquivalentHours = m.AnnualEnergy_kWh*1000/m.PeakPower_W;
        m.ChargingRuns = nnz(active & ~[false;active(1:end-1)]);
        t.TimeZone = cfg.localTimeZone;
        m.ChargingDays = numel(unique(dateshift(t(active),'start','day')));
        m.HomeChargingEnergy_kWh = m.AnnualEnergy_kWh;
        m.TotalKnownChargingEnergy_kWh = m.HomeChargingEnergy_kWh + ...
            m.WorkChargingEnergy_kWh;
        m.HomeChargingShare_pct = 100*m.HomeChargingEnergy_kWh / ...
            m.TotalKnownChargingEnergy_kWh;
        Profiles(k).Metadata = m;
    end
    Catalog = struct2table(vertcat(Profiles.Metadata));
    [Catalog,order] = sortrows(Catalog,{'Dataset','SourceYear','ProfileID'});
    Profiles = Profiles(order);
    expectedIDs = HC.MatchedElectricVehicleProfileID(HC.HasMatchedElectricVehicle & ...
        ismember(HC.Dataset,cfg.sources));
    assert(all(ismember(expectedIDs,Catalog.ProfileID)), ...
        'Missing matched EV. Rebuild household and EV libraries.');

    L = describeProfiles(Profiles,Catalog,SelectionAudit,"ElectricVehicle",cfg);
    L.metadata.SelectionPolicy = "Home charging only; original household links retained; transferable profiles";
    L.LinkAudit = LinkAudit;
    Summary = table;
    for source = unique(Catalog.Dataset,'stable')'
        sel = Catalog.Dataset==source;
        for y = unique(Catalog.SourceYear(sel))'
            Summary = [Summary; electricVehicleSummary(Catalog(sel & ...
                Catalog.SourceYear==y,:),source,y)]; %#ok<AGROW>
        end
        Summary = [Summary; electricVehicleSummary(Catalog(sel,:),source,NaN)]; %#ok<AGROW>
    end
    HouseholdTypeSummary = table;
    for type = unique(Catalog.HouseholdType,'stable')'
        T = Catalog(Catalog.HouseholdType==type,:);
        E = T.HomeChargingEnergy_kWh;
        row = table(type,height(T),min(E),median(E),mean(E),max(E), ...
            'VariableNames',{'HouseholdType','Profiles','MinEnergy_kWh', ...
            'MedianEnergy_kWh','MeanEnergy_kWh','MaxEnergy_kWh'});
        HouseholdTypeSummary = [HouseholdTypeSummary;row]; %#ok<AGROW>
    end
    L.Summary = Summary;
    L.HouseholdTypeSummary = HouseholdTypeSummary;
end

function L = describeProfiles(Profiles,Catalog,SelectionAudit,technology,cfg)
    n = numel(Profiles);
    monthly = nan(n,12);
    weekdayPower = nan(n,96);
    weekendPower = nan(n,96);
    EnergyError_kWh = nan(n,1);
    for k = 1:n
        p = Profiles(k);
        m = p.Metadata;
        t = p.Time(:);
        power = p.Power_W(:);
        energy = p.Energy_kWh(:);
        assert(isdatetime(t) && strcmp(t.TimeZone,'UTC'), ...
            'Expected UTC timestamps: %s',m.ProfileID);
        assert(numel(t)==numel(power) && numel(t)==numel(energy), ...
            'Profile array size mismatch: %s',m.ProfileID);
        assert(numel(t)==m.ExpectedIntervals && all(~isnat(t)), ...
            'Incomplete timestamp grid: %s',m.ProfileID);
        assert(m.Resolution_min==cfg.intervalMinutes && ...
            all(minutes(diff(t))==cfg.intervalMinutes), ...
            'Unexpected time resolution: %s',m.ProfileID);
        assert(all(isfinite(power) & power>=0) && all(isfinite(energy) & energy>=0), ...
            'Invalid power or energy: %s',m.ProfileID);
        assert(max(abs(energy-power/4000))<1e-8, ...
            'Power/energy conversion error: %s',m.ProfileID);
        if technology=="ElectricVehicle"
            assert(isequal(power,p.RawPower_W(:)), ...
                'Raw home power mismatch: %s',m.ProfileID);
        end
        EnergyError_kWh(k) = sum(energy)-m.AnnualEnergy_kWh;
        assert(abs(EnergyError_kWh(k))<1e-6*max(1,sum(energy)), ...
            'Annual energy metadata mismatch: %s',m.ProfileID);

        % Local-clock diagnostics only; original UTC samples stay unchanged.
        t.TimeZone = cfg.localTimeZone;
        slot = 4*hour(t)+floor(minute(t)/15)+1;
        day = weekday(t);
        isWeekend = day==1 | day==7;
        for j = 1:12
            monthly(k,j) = sum(energy(month(t)==j));
        end
        for j = 1:96
            weekdayPower(k,j) = mean(power(slot==j & ~isWeekend),'omitnan');
            weekendPower(k,j) = mean(power(slot==j & isWeekend),'omitnan');
        end
    end
    assert(all(abs(sum(monthly,2)-Catalog.AnnualEnergy_kWh)<1e-5), ...
        'Monthly energy conservation check failed.');
    Validation = table(Catalog.ProfileID,EnergyError_kWh, ...
        'VariableNames',{'ProfileID','AnnualEnergyError_kWh'});
    MonthlyEnergy = array2table(monthly,'VariableNames', ...
        cellstr("Month"+compose('%02d',1:12)));
    MonthlyEnergy = addvars(MonthlyEnergy,Catalog.ProfileID, ...
        'Before',1,'NewVariableNames','ProfileID');
    TypicalDay = struct('ProfileID',Catalog.ProfileID, ...
        'Hour',(0:95)'/4,'Weekday_W',weekdayPower,'Weekend_W',weekendPower);

    metadata = struct;
    metadata.Technology = technology;
    metadata.Version = "V6";
    metadata.TimeConvention = "Original source UTC interval starts";
    metadata.PowerConvention = "Positive active consumption [W]";
    metadata.IntervalMinutes = cfg.intervalMinutes;
    metadata.Processing = "Complete eligible annual series in source time; original values retained";
    metadata.SourceFiles = unique(Catalog.SourceFile,'stable');
    metadata.MonthlyConvention = "Calendar month number in Austrian local time";
    metadata.TypicalDayConvention = "Mean by local quarter-hour and day type";
    metadata.DatasetDOIs = ["10.5281/zenodo.5642902","10.24406/fordatis/408"];
    L = struct('Profiles',Profiles,'Catalog',Catalog,'MonthlyEnergy',MonthlyEnergy, ...
        'TypicalDay',TypicalDay,'Validation',Validation,'SelectionAudit',SelectionAudit, ...
        'metadata',metadata,'cfg',cfg);
end

function P = harmonizeMetadata(P)
    % Keep the union of importer fields. Add missing scalar values by type.
    names = fieldnames(P(1).Metadata);
    examples = P(1).Metadata;
    for k = 2:numel(P)
        m = P(k).Metadata;
        extra = setdiff(fieldnames(m),names,'stable');
        for j = 1:numel(extra)
            key = extra{j};
            examples.(key) = m.(key);
            names{end+1,1} = key; %#ok<AGROW>
        end
    end
    for k = 1:numel(P)
        m = P(k).Metadata;
        absent = setdiff(names,fieldnames(m),'stable');
        for j = 1:numel(absent)
            key = absent{j}; v = examples.(key);
            if isstring(v), m.(key) = "Unknown";
            elseif isnumeric(v) && isscalar(v), m.(key) = NaN;
            elseif islogical(v) && isscalar(v), m.(key) = false;
            else, error('Unsupported metadata field: %s',key);
            end
        end
        if m.Dataset=="WPuQ"
            m.SelectionScope = "SingleFamily";
            m.BuildingID = m.PhysicalHouseholdID;
            m.HeatPumpVariant = "Unknown";
            m.ChargingLocation = "NotApplicable";
            % WPuQ importer constructs a complete UTC calendar grid.
            m.CompleteCalendar = numel(P(k).Time)==m.ExpectedIntervals;
        end
        P(k).Metadata = orderfields(m,sort(fieldnames(m)));
    end
end

function row = householdSummary(T,source,y)
    E = T.AnnualEnergy_kWh;
    row = table(source,y,height(T),numel(unique(T.PhysicalHouseholdID)), ...
        nnz(T.HasMatchedHeatPump),nnz(T.HasMatchedElectricVehicle), ...
        min(E),median(E),mean(E),max(E),max(T.PeakPower_W), ...
        'VariableNames',{'Dataset','SourceYear','Profiles','DistinctHouseholds', ...
        'MatchedHeatPumps','MatchedEVs','MinEnergy_kWh','MedianEnergy_kWh', ...
        'MeanEnergy_kWh','MaxEnergy_kWh','MaxPeakPower_W'});
end

function row = heatPumpSummary(T,source,category,y)
    E = T.AnnualEnergy_kWh;
    ids = T.BuildingID;
    row = table(source,category,y,height(T),numel(unique(ids)), ...
        nnz(T.HasMatchedHousehold),min(E),median(E),mean(E),max(E), ...
        max(T.PeakPower_W), ...
        'VariableNames',{'Dataset','LibraryCategory','SourceYear', ...
        'Profiles','DistinctBuildings','MatchedHouseholds', ...
        'MinEnergy_kWh','MedianEnergy_kWh','MeanEnergy_kWh', ...
        'MaxEnergy_kWh','MaxPeakPower_W'});
end

function row = electricVehicleSummary(T,source,y)
    E = T.HomeChargingEnergy_kWh;
    row = table(source,y,height(T),nnz(T.HasMatchedHousehold), ...
        min(E),median(E),mean(E),max(E),max(T.PeakPower_W), ...
        mean(T.ActiveFraction_pct),nnz(T.WorkChargingEnergy_kWh>0), ...
        'VariableNames',{'Dataset','SourceYear','Profiles', ...
        'MatchedHouseholds','MinEnergy_kWh','MedianEnergy_kWh', ...
        'MeanEnergy_kWh','MaxEnergy_kWh','MaxPeakPower_W', ...
        'MeanActiveFraction_pct','VehiclesWithWorkCharging'});
end

function groups = findLoadGroups(node)
    groups = {};
    if ~isempty(regexp(node.Name, ...
            '^/(NO_PV|WITH_PV)/SFH\d+/(HOUSEHOLD|HEATPUMP)$','once'))
        groups = {node};
        return;
    end
    for k = 1:numel(node.Groups)
        groups = [groups;findLoadGroups(node.Groups(k))]; %#ok<AGROW>
    end
end

function p = readProfile(file,fileName,group,y,Time,expectedIndex,cfg)
    path = group.Name;
    tokens = split(string(path),'/');
    hasPV = tokens(2)=="WITH_PV";
    house = tokens(3);
    isHousehold = tokens(4)=="HOUSEHOLD";
    if isHousehold, technology = "Household";
    else, technology = "HeatPump"; end
    data = h5read(file,[path '/table']);
    rawIndex = double(compoundColumn(data,'index'));
    rawPower = double(compoundColumn(data,'P_TOT'));
    assert(numel(rawIndex)==numel(rawPower) && ~isempty(rawIndex), ...
        'Invalid compound table: %s',path);
    assert(all(isfinite(rawIndex)) && all(mod(rawIndex,900)==0), ...
        'Expected UNIX seconds on quarter-hour grid: %s',path);
    assert(all(diff(rawIndex)>0), ...
        'Duplicate or non-increasing source timestamps: %s',path);
    assert(any(rawIndex>=expectedIndex(1) & rawIndex<=expectedIndex(end)), ...
        'Timestamp / filename year mismatch: %s',path);
    [inside,loc] = ismember(rawIndex,expectedIndex);
    raw = nan(size(Time));
    raw(loc(inside)) = rawPower(inside);
    if any(~inside)
        warning('%s: %d source rows outside UTC year.',path,nnz(~inside));
    end
    % Keep raw aligned values; unusable samples remain NaN in Power_W.
    power = raw;
    power(~isfinite(power) | power<0) = NaN;
    energy = power * (cfg.intervalMinutes/60) / 1000;
    valid = isfinite(power);
    complete = all(valid);
    estimated = hasPV && isHousehold;
    admissible = ~estimated || cfg.includeEstimatedPVHouseholds;
    known = NaN; peak = NaN;
    if any(valid)
        known = sum(energy(valid));
        peak = max(power(valid));
    end
    annual = NaN;
    if complete, annual = known; end

    m = struct;
    m.Dataset = "WPuQ";
    m.PhysicalHouseholdID = "WPuQ_"+house;
    m.LinkedHouseholdID = "WPuQ_"+string(y)+"_"+house;
    m.ProfileID = m.LinkedHouseholdID+"_"+technology;
    m.Technology = technology;
    m.DataType = "Measured";
    if estimated, m.DataType = "EstimatedPVAdjusted"; end
    m.BuildingType = "SingleFamily";
    m.HouseholdType = "Unknown";
    m.SourceYear = y;
    m.SourceFile = string(fileName);
    m.SourceGroup = string(path);
    m.SourceHasPV = hasPV;
    m.EstimatedBaseDemand = estimated;
    m.LivingArea_m2 = numericAttribute(group,'living_space');
    m.NumberOfInhabitants = numericAttribute(group,'n_inhabitants');
    m.Resolution_min = cfg.intervalMinutes;
    m.ExpectedIntervals = numel(Time);
    m.SourceRows = numel(rawIndex);
    m.OutsideYearRows = nnz(~inside);
    m.MissingIntervals = nnz(~isfinite(raw));
    m.NegativeIntervals = nnz(isfinite(raw) & raw<0);
    m.ZeroIntervals = nnz(power==0);
    m.ValidIntervals = nnz(valid);
    m.Coverage_pct = 100*nnz(valid)/numel(Time);
    m.KnownEnergy_kWh = known;
    m.AnnualEnergy_kWh = annual;
    m.PeakPower_W = peak;
    m.CompleteYear = complete;
    m.AnnualEligible = complete && admissible && known>0 && all(inside);
    p = struct('Time',Time,'Power_W',power,'Energy_kWh',energy, ...
        'RawPower_W',raw,'Metadata',m);
end

function x = compoundColumn(data,name)
    assert(isstruct(data) && isfield(data,name), ...
        'Missing HDF5 compound field %s.',name);
    if isscalar(data)
        x = data.(name);
    else
        x = vertcat(data.(name));
    end
    assert(isnumeric(x),'Expected numeric field %s.',name);
    x = x(:);
end

function value = numericAttribute(group,name)
    value = NaN;
    idx = find(strcmp({group.Attributes.Name},name),1);
    if isempty(idx), return; end
    v = group.Attributes(idx).Value;
    if isnumeric(v) && isscalar(v), value = double(v); end
end

function [T,Time,a] = readLoadCSV(file,relative,cfg)
    opts = detectImportOptions(file,'Delimiter',';', ...
        'VariableNamingRule','preserve','Encoding','UTF-8');
    % The first column has an empty header in the original CSV.
    opts = setvartype(opts,opts.VariableNames{1},'string');
    numericNames = opts.VariableNames(2:end);
    numericNames = numericNames(~strcmp(numericNames,'trip_id'));
    opts = setvartype(opts,numericNames,'double');
    T = readtable(file,opts);
    iso = string(T{:,1});
    assert(all(~ismissing(iso) & strlength(iso)==25), ...
        'Unexpected ISO datetime format in %s.',char(relative));
    % Parse the explicit offset instead of guessing local daylight saving.
    wall = datetime(extractBetween(iso,1,19), ...
        'InputFormat','yyyy-MM-dd HH:mm:ss','TimeZone','UTC');
    signText = extractBetween(iso,20,20);
    assert(all(signText=="+" | signText=="-"),'Invalid UTC offset.');
    sign = ones(size(iso)); sign(signText=="-") = -1;
    offset = sign.*(60*str2double(extractBetween(iso,21,22)) + ...
        str2double(extractBetween(iso,24,25)));
    Time = wall-minutes(offset); Time = Time(:);
    rawUnix = numericColumn(T,"unixtimestamp");
    assert(all(~isnat(Time)) && all(isfinite(rawUnix)), ...
        'Invalid timestamp in %s.',char(relative));
    assert(all(seconds(diff(Time))==60*cfg.intervalMinutes), ...
        'Non-contiguous or duplicate ISO timestamps in %s.',char(relative));
    local = Time; local.TimeZone = 'Europe/Berlin';
    assert(all(tzoffset(local)==minutes(offset)), ...
        'ISO offsets do not agree with Europe/Berlin.');
    y = year(local(1));
    start = datetime(y,1,1,'TimeZone','Europe/Berlin');
    finish = datetime(y+1,1,1,'TimeZone','Europe/Berlin');
    expected = round(minutes(finish-start)/cfg.intervalMinutes);
    complete = numel(Time)==expected && local(1)==start && ...
        local(end)==finish-minutes(cfg.intervalMinutes);
    delta = rawUnix-posixtime(Time);
    a = struct;
    a.SourceFile = relative;
    a.SourceYear = y;
    a.StartUTC = Time(1);
    a.EndUTCExclusive = Time(end)+minutes(cfg.intervalMinutes);
    a.SourceRows = numel(Time);
    a.ExpectedIntervals = expected;
    a.CompleteCalendar = complete;
    a.MismatchRows = nnz(abs(delta)>1e-6);
    a.MinOffset_s = min(delta);
    a.MaxOffset_s = max(delta);
    a.TimestampConvention = "ISO datetime with explicit offset";
end

function m = commonMetadata(a,technology,buildingID,file,column,cfg)
    % Common fields match the WPuQ reader. The final fields describe CINES.
    m = struct;
    m.Dataset = "CINES-REC-CITY";
    m.PhysicalHouseholdID = "";
    m.LinkedHouseholdID = "";
    m.ProfileID = "";
    m.Technology = technology;
    m.DataType = "Synthetic";
    m.BuildingType = "MultiFamily";
    m.HouseholdType = "Unknown";
    m.SourceYear = a.SourceYear;
    m.SourceFile = file;
    m.SourceGroup = column;
    m.SourceHasPV = false; % No PV component in these demand files.
    m.EstimatedBaseDemand = false; % No PV-based reconstruction.
    m.LivingArea_m2 = NaN;
    m.NumberOfInhabitants = NaN;
    m.Resolution_min = cfg.intervalMinutes;
    m.ExpectedIntervals = a.ExpectedIntervals;
    m.SourceRows = a.SourceRows;
    m.OutsideYearRows = 0;
    m.MissingIntervals = NaN;
    m.NegativeIntervals = NaN;
    m.ZeroIntervals = NaN;
    m.ValidIntervals = NaN;
    m.Coverage_pct = NaN;
    m.KnownEnergy_kWh = NaN;
    m.AnnualEnergy_kWh = NaN;
    m.PeakPower_W = NaN;
    m.CompleteYear = false;
    m.AnnualEligible = false;
    m.BuildingID = buildingID;
    m.ApartmentNumber = NaN;
    m.NumberOfApartments = NaN;
    m.SelectionScope = "Unknown";
    m.HeatPumpVariant = "NotApplicable";
    m.ChargingLocation = "NotApplicable";
    m.WorkChargingEnergy_kWh = NaN;
    m.TimestampMismatchRows = a.MismatchRows;
    m.TimestampMinOffset_s = a.MinOffset_s;
    m.TimestampMaxOffset_s = a.MaxOffset_s;
    m.CompleteCalendar = a.CompleteCalendar;
end

function p = makeProfile(Time,power_kW,m,cfg)
    raw = 1000*power_kW(:);
    power = raw;
    power(~isfinite(power) | power<0) = NaN;
    energy = power*cfg.intervalMinutes/60/1000;
    valid = isfinite(power);
    m.MissingIntervals = nnz(~isfinite(raw)) + ...
        max(0,m.ExpectedIntervals-numel(raw));
    m.NegativeIntervals = nnz(isfinite(raw) & raw<0);
    m.ZeroIntervals = nnz(power==0);
    m.ValidIntervals = nnz(valid);
    m.Coverage_pct = 100*nnz(valid)/m.ExpectedIntervals;
    if any(valid)
        m.KnownEnergy_kWh = sum(energy(valid));
        m.PeakPower_W = max(power(valid));
    end
    m.CompleteYear = m.CompleteCalendar && all(valid);
    if m.CompleteYear, m.AnnualEnergy_kWh = m.KnownEnergy_kWh; end
    timeOK = m.TimestampMismatchRows==0;
    % Opt-in is restricted to the specific audited variable HP discrepancy.
    if cfg.acceptVariableHPTimestampMismatch && ...
            m.HeatPumpVariant=="VariableSpeed"
        timeOK = timeOK || (m.TimestampMinOffset_s==0 && ...
            m.TimestampMaxOffset_s==420 && ...
            m.TimestampMismatchRows==numel(raw)-1);
    end
    m.AnnualEligible = m.CompleteYear && timeOK && m.KnownEnergy_kWh>0;
    p = struct('Time',Time,'Power_W',power,'Energy_kWh',energy, ...
        'RawPower_W',raw,'Metadata',m);
end

function x = numericColumn(T,name)
    assert(ismember(name,string(T.Properties.VariableNames)), ...
        'Missing CSV column %s.',char(name));
    x = T.(char(name));
    assert(isnumeric(x),'Expected numeric CSV column %s.',char(name));
    x = double(x(:));
end

function n = buildingNumber(name)
    tok = regexp(name,'^building_(\d+)\.csv$','tokens','once');
    assert(~isempty(tok),'Unexpected building filename: %s',name);
    n = str2double(tok{1});
end

function id = apartmentID(b,a)
    id = "CINES_B"+string(b)+"_A"+string(a);
end

function id = yearID(y,physicalID)
    id = "CINES_"+string(y)+"_"+extractAfter(physicalID,"CINES_");
end

function publishLibraries(outputFolder,libraries,PairCounts,thesisFolder,reportPairs,EVCount,cfg)
    if ~isfolder(outputFolder), mkdir(outputFolder); end
    staging = tempname(outputFolder);
    mkdir(staging);
    removeStaging = onCleanup(@() rmdir(staging,'s')); %#ok<NASGU>
    for i = 1:numel(libraries)
        L = libraries{i};
        prefix = L.metadata.Technology;
        save(fullfile(staging,prefix+"_profiles.mat"),'-struct','L','-v7');
        if cfg.writeCSV
            names = intersect(fieldnames(L),{'Catalog','Summary','MonthlyEnergy', ...
                'Validation','SelectionAudit','LinkAudit','HouseholdTypeSummary'},'stable');
            for j = 1:numel(names)
                writetable(L.(names{j}),fullfile(staging,prefix+"_"+names{j}+".csv"));
            end
        end
    end
    if cfg.writeCSV
        writetable(PairCounts,fullfile(staging,'PoolPairsByYear.csv'));
    end
    thesisName = 'Neighbour_profile_preprocessing.csv';
    if cfg.writeThesisResults
        if ~isfolder(thesisFolder), mkdir(thesisFolder); end
        writeThesisResults(fullfile(staging,thesisName),cfg.reportSourceYear,reportPairs,EVCount);
    end

    % Publish only after every requested file has been written successfully.
    % A local file lock serialises writers and releases when MATLAB exits.
    guard = java.io.RandomAccessFile(fullfile(outputFolder,'.profile-pool.lock'),'rw');
    closeGuard = onCleanup(@() guard.close()); %#ok<NASGU>
    channel = guard.getChannel();
    lock = channel.lock(); %#ok<NASGU>
    entries = dir(staging);
    entries = entries(~[entries.isdir]);
    backup = tempname(outputFolder);
    mkdir(backup);
    existed = false(numel(entries),1);
    targets = strings(numel(entries),1);
    written = 0;
    try
        for i = 1:numel(entries)
            name = entries(i).name;
            folder = outputFolder;
            if strcmp(name,thesisName), folder = thesisFolder; end
            targets(i) = fullfile(folder,name);
            existed(i) = isfile(targets(i));
            if existed(i), copyfile(targets(i),fullfile(backup,name)); end
            movefile(fullfile(staging,name),targets(i),'f');
            written = i;
        end
    catch err
        for i = written:-1:1
            if existed(i)
                movefile(fullfile(backup,entries(i).name),targets(i),'f');
            else
                delete(targets(i));
            end
        end
        rmdir(backup,'s');
        rethrow(err);
    end
    rmdir(backup,'s');
end

function writeThesisResults(path,year,pairs,vehicles)
    Key = ["ReportSourceYear";"PairedHomes";"HomeEVProfiles"];
    Value = [year;pairs;vehicles];
    Unit = ["year";"households";"profiles"];
    Display = string(Value);
    Context = ["WPuQ reporting year";"Matched WPuQ houses in reporting year"; ...
        "CINES residential EV charging profiles"];
    PeriodStartUTC = repmat("",3,1);
    PeriodEndUTCExclusive = PeriodStartUTC;
    GeneratedUTC = repmat(string(datetime('now','TimeZone','UTC', ...
        'Format',"yyyy-MM-dd'T'HH:mm:ss'Z'")),3,1);
    result = table(Key,Value,Unit,Display,Context,PeriodStartUTC,PeriodEndUTCExclusive,GeneratedUTC);
    writetable(result,path,'QuoteStrings',false);
end
