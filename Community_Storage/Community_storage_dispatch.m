function T = Community_storage_dispatch(F,D,capacities,battery,multi,cfg,annual)
% Direct energy sharing and community battery dispatch
% Purpose      Calculate the shared energy and grid exchange for each tested community
%              battery capacity from one producer export series and one neighbour demand
%              series.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (V6)
%
% Run          Called by Community_storage_sizing.m as T =
%              Community_storage_dispatch(export,demand,capacities,battery,multi,cfg,annual).
% Input        Quarter-hour producer export and aggregate neighbour demand in kWh, nominal
%              capacities in kWh, Chapter 4 battery and MultiPlus parameters, AC limits and
%              annual reporting mask.
% Output       One row per capacity with direct and storage-mediated sharing, residual grid
%              flows, losses, opening and closing energy and model-range flags.
% Conventions  Meet simultaneous demand first. Start community storage at its discharge
%              reserve. Hold the power limits fixed as capacity changes. A zero-capacity
%              community has no converter standby.
% Quality      Check for grid charging, supply in excess of demand, negative losses and
%              annual energy imbalance. The sizing script compares dispatch against the
%              producer component models.
% AI support   AI tools assisted with restructuring, documentation and verification.

%% 1. Check interval series and capacity limits
producerExport = F(:);
neighbourDemand = D(:);
annual = annual(:);
capacities = capacities(:)';
assert(isequal(size(producerExport),size(neighbourDemand),size(annual)) && ...
    islogical(annual) && any(annual),'Export, demand and annual mask must share a grid.');
assert(all(isfinite(producerExport) & producerExport>=0) && ...
    all(isfinite(neighbourDemand) & neighbourDemand>=0),'Invalid energy input.');
validateattributes(capacities,{'numeric'},{'real','finite','nonempty','nonnegative','increasing'});
assert(capacities(1)==0,'Include zero community capacity as the direct-sharing baseline.');
studyRows = find(annual);
assert(all(diff(studyRows)==1),'Annual window must be continuous.');
etaCharge = battery.EtaCharge;
etaDischarge = battery.EtaDischarge;
assert(etaCharge>0 && etaCharge<=1 && etaDischarge>0 && etaDischarge<=1 && ...
    battery.SeparateStandby_W==0,'Check battery efficiencies and standby accounting.');
minEnergy = capacities*battery.SOCMin_pct/100;
maxEnergy = capacities*battery.SOCMax_pct/100;
assert(all(minEnergy>=0 & minEnergy<=maxEnergy & maxEnergy<=capacities));
assert(all(isfinite([cfg.multiACChargeMax_W cfg.multiACDischargeMax_W ...
    battery.ChargePowerMax_W battery.DischargePowerMax_W])) && ...
    min([cfg.multiACChargeMax_W cfg.multiACDischargeMax_W ...
    battery.ChargePowerMax_W battery.DischargePowerMax_W])>=0,'Invalid power limits.');

%% 2. Share producer export directly, then request the residual AC exchange
direct = min(producerExport,neighbourDemand);
surplus = producerExport-direct;
deficit = neighbourDemand-direct;
wattsPerIntervalKWh = 1000/0.25;
targetAC_W = min(max((surplus-deficit)*wattsPerIntervalKWh, ...
    -cfg.multiACDischargeMax_W),cfg.multiACChargeMax_W);
[requestedDC_W,~,targetOutsideFit] = MultiPlus_model(targetAC_W,multi,'ac_to_dc');
request = requestedDC_W/wattsPerIntervalKWh;
charge = min(max(request,0),battery.ChargePowerMax_W/wattsPerIntervalKWh);
draw = min(max(-request,0),battery.DischargePowerMax_W/wattsPerIntervalKWh);

%% 3. Advance all capacities chronologically, including any warm-up intervals
state = minEnergy;
terminal = zeros(numel(request),numel(capacities));
for k = 1:studyRows(end)
    if k==studyRows(1), opening = state; end
    accepted = min(charge(k),max(0,maxEnergy-state)/etaCharge);
    supplied = min(draw(k),max(0,state-minEnergy)*etaDischarge);
    terminal(k,:) = accepted-supplied;
    state = min(maxEnergy,max(minEnergy,state+etaCharge*accepted-supplied/etaDischarge));
end
closing = state;

%% 4. Recover feasible AC exchange and report annual energy flows
dc = terminal(annual,:);
ac = zeros(size(dc));
outside = false(size(dc));
targetAC = targetAC_W(annual)/wattsPerIntervalKWh;
unlimitedOutside = targetOutsideFit(annual);
requested = request(annual);
for j = 2:numel(capacities)
    % The forward model already gives the AC operating point for a fully
    % accepted request. Invert only the distinct constrained DC energies.
    limited = dc(:,j)~=requested;
    ac(:,j) = targetAC;
    outside(:,j) = unlimitedOutside;
    if any(limited)
        [distinctDC,~,index] = unique(dc(limited,j));
        [feasibleAC_W,~,inverseOutside] = MultiPlus_model( ...
            distinctDC*wattsPerIntervalKWh,multi,'dc_to_ac');
        ac(limited,j) = feasibleAC_W(index)/wattsPerIntervalKWh;
        outside(limited,j) = inverseOutside(index);
    end
end
s = surplus(annual);
d = deficit(annual);
delivered = max(-ac,0);
assert(all(delivered<=d+1e-8,'all'),'Storage supply exceeds residual demand.');
assert(all(dc<=s+1e-8,'all'),'Community battery charged from the grid.');
unsharedExport = max(s-max(ac,0),0);
standbyImport = max(ac-s,0);
remainingDemand = max(d-delivered,0);
loss = ac-dc + max(dc,0)*(1-etaCharge) + max(-dc,0)*(1/etaDischarge-1);
balance = sum(s)+sum(standbyImport,1)-sum(unsharedExport,1)-sum(delivered,1) ...
    -sum(loss,1)-(closing-opening);
assert(max(abs(balance))<1e-6 && all(loss>=-1e-8,'all'),'Community storage balance failed.');
T = table(capacities',repmat(sum(direct(annual)),numel(capacities),1), ...
    sum(delivered,1)',sum(remainingDemand,1)',sum(unsharedExport,1)',sum(standbyImport,1)', ...
    sum(loss,1)',opening',closing',sum(outside,1)', ...
    'VariableNames',{'Capacity_kWh','DirectShared_kWh','StorageShared_kWh', ...
    'NeighbourGridPurchase_kWh','UnsharedExport_kWh','StorageGridImport_kWh', ...
    'StorageLoss_kWh','OpeningEnergy_kWh','ClosingEnergy_kWh','OutsideFitQuarters'});
T.NetGridPurchaseSaving_kWh = T.NeighbourGridPurchase_kWh(1) ...
    -T.NeighbourGridPurchase_kWh-T.StorageGridImport_kWh;
T.SavingPerAddedBlock_kWh = [NaN;diff(T.NetGridPurchaseSaving_kWh)];
end
