#define main WidgetMain
#include "main.m"
#undef main
static void CheckUI(BOOL ok,const char *name){if(!ok){fprintf(stderr,"FAIL: %s\n",name);exit(1);}}
int main(void){@autoreleasepool{
    (void)NSApplication.sharedApplication;
    UsageCardView *card=[[UsageCardView alloc] initWithFrame:NSMakeRect(0,0,344,164)];
    [card updateWithRemainingPercent:84 nextResetAt:1793514021];[card updateBankedResets:2];[card updateActiveAgents:3 lifetime:163];
    [card updateLifetimeTokens:2100000000];
    [card updateConsumptionRate:250000];
    CheckUI(card.backgroundArt!=nil,"approved full background loads");
    for(NSButton *b in card.rangeButtons)CheckUI(NSMaxY(b.frame)<NSMinY(card.lifetimeLabel.frame),"selectors do not overlap footer");
    CheckUI(card.modeButton.image!=nil,"OpenAI image loads");
    CheckUI(card.accessibilityChildren.count==5,"usage metrics and controls are accessible");
    CheckUI([card.accessibilityValue containsString:@"250000 tokens per minute"],"token value exposed");
    __block NSInteger chosen=-1;card.rangeChangedHandler=^(NSInteger index){chosen=index;};
    for(NSInteger i=0;i<3;i++){
        [card.rangeButtons[i] performClick:nil];
        CheckUI(chosen==i&&card.selectedRangeIndex==i&&card.rangeButtons[i].state==NSControlStateValueOn,"every range triggers matching selection");
    }
    [card.rangeButtons[2] performClick:nil];CheckUI(chosen==2&&card.selectedRangeIndex==2,"24 hour control updates selection");
    [card.modeButton performClick:nil];
    CheckUI(card.agentsMode&&card.rangeButtons[0].hidden&&[card.lifetimeLabel.stringValue containsString:@"163"],"OpenAI button switches agents and lifetime");
    CheckUI([card.accessibilityValue containsString:@"3 active local agents"],"active count accessible");
    CheckUI([card.accessibilityValue containsString:@"yellow 10 through 99, red 100 or more"]&&[card.toolTip containsString:@"green 0–9, yellow 10–99, red 100 or more"],"agent descriptions match gauge bands");
    [card updateBankedResets:-1];CheckUI([card.accessibilityValue containsString:@"Banked reset count unavailable"],"unknown bank is not negative");
    [card.modeButton performClick:nil];CheckUI(!card.agentsMode&&!card.rangeButtons[0].hidden&&[card.lifetimeLabel.stringValue containsString:@"2.10B"],"return to tokens restores lifetime and selection");
    [card showLoadError:@"offline"];CheckUI([card.accessibilityValue containsString:@"Account usage unavailable"],"offline account accessible");
    [card updateConsumptionRate:NAN];CheckUI([card.toolTip isEqual:@"Token rate unavailable"],"no NaN in tooltip");
    puts("PASS: native controls, mode switch, selection callback, lifetime restoration, OpenAI asset, accessibility");return 0;
}}
