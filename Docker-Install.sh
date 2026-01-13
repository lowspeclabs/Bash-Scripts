#!/bin/bash

# Docker Installation Script for Debian and Ubuntu
# This script installs Docker Engine on Debian-based systems.
# It handles OS detection, prerequisite installation, repository setup,
# Docker installation, and optional user creation.

set -e

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Global variables
DISTRO_ID=""
DISTRO_CODENAME=""

# -----------------------------------------------------------------------------
# Function: check_root
# Description: Checks if the script is running with root privileges.
# -----------------------------------------------------------------------------
check_root() {
    if [[ $EUID -ne 0 ]]; then
       echo -e "${RED}Error: This script must be run as root${NC}"
       exit 1
    fi
}

# -----------------------------------------------------------------------------
# Function: detect_os
# Description: Detects the operating system and sets global variables.
# -----------------------------------------------------------------------------
detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        DISTRO_ID=$ID
        DISTRO_CODENAME=$VERSION_CODENAME
    else
        echo -e "${RED}Error: Unable to detect OS. /etc/os-release not found.${NC}"
        exit 1
    fi

    # Normalize DISTRO_ID for Ubuntu/Debian check
    if [[ "$DISTRO_ID" != "ubuntu" && "$DISTRO_ID" != "debian" ]]; then
         # Fallback check for ID_LIKE (e.g., Linux Mint usually has ID_LIKE=ubuntu)
         if [[ "$ID_LIKE" == *"ubuntu"* ]]; then
             DISTRO_ID="ubuntu"
         elif [[ "$ID_LIKE" == *"debian"* ]]; then
             DISTRO_ID="debian"
         else
             echo -e "${RED}Error: Unsupported distribution '$DISTRO_ID'. This script supports Debian and Ubuntu.${NC}"
             exit 1
         fi
    fi

    # If VERSION_CODENAME is empty, we warn. We will try to fix it with lsb_release later if needed.
    if [[ -z "$DISTRO_CODENAME" ]]; then
        echo -e "${YELLOW}Warning: VERSION_CODENAME not found in /etc/os-release.${NC}"
    fi

    echo -e "${GREEN}Detected OS: $DISTRO_ID ($DISTRO_CODENAME)${NC}"
}

# -----------------------------------------------------------------------------
# Function: update_system
# Description: Updates the package index.
# -----------------------------------------------------------------------------
update_system() {
    echo -e "${YELLOW}Updating package index...${NC}"
    apt-get update
}

# -----------------------------------------------------------------------------
# Function: install_prerequisites
# Description: Installs necessary packages for adding the repository.
# -----------------------------------------------------------------------------
install_prerequisites() {
    echo -e "${YELLOW}Installing prerequisites...${NC}"
    apt-get install -y \
        ca-certificates \
        curl \
        gnupg \
        lsb-release

    # If DISTRO_CODENAME was missing, try to get it now that lsb-release is installed
    if [[ -z "$DISTRO_CODENAME" ]]; then
        DISTRO_CODENAME=$(lsb_release -cs)
        echo -e "${GREEN}Detected Codename via lsb_release: $DISTRO_CODENAME${NC}"
    fi
}

# -----------------------------------------------------------------------------
# Function: setup_docker_repo
# Description: Adds the Docker GPG key and repository.
# -----------------------------------------------------------------------------
setup_docker_repo() {
    echo -e "${YELLOW}Setting up Docker repository...${NC}"

    # Create directory for apt keyrings
    install -m 0755 -d /etc/apt/keyrings

    # Determine the correct download URL based on the distro
    local download_url="https://download.docker.com/linux/$DISTRO_ID"

    # Add Docker's official GPG key
    # Remove existing key if it exists to avoid conflicts/corruption
    if [ -f /etc/apt/keyrings/docker.gpg ]; then
        rm -f /etc/apt/keyrings/docker.gpg
    fi

    echo -e "${YELLOW}Downloading GPG key from $download_url/gpg...${NC}"
    curl -fsSL "$download_url/gpg" | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg

    # Set up the Docker repository
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] $download_url \
      $DISTRO_CODENAME stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null

    echo -e "${GREEN}Repository set up successfully.${NC}"
}

# -----------------------------------------------------------------------------
# Function: install_docker_engine
# Description: Installs Docker packages.
# -----------------------------------------------------------------------------
install_docker_engine() {
    # Update package index again to include the new repo
    echo -e "${YELLOW}Updating package index with Docker repository...${NC}"
    apt-get update

    echo -e "${YELLOW}Installing Docker Engine...${NC}"
    apt-get install -y \
        docker-ce \
        docker-ce-cli \
        containerd.io \
        docker-buildx-plugin \
        docker-compose-plugin

    # Start and enable Docker service
    echo -e "${YELLOW}Starting Docker service...${NC}"
    systemctl start docker
    systemctl enable docker
}

# -----------------------------------------------------------------------------
# Function: verify_installation
# Description: Verifies the installation by printing version and running hello-world.
# -----------------------------------------------------------------------------
verify_installation() {
    echo -e "${YELLOW}Verifying Docker installation...${NC}"
    docker --version

    echo -e "${YELLOW}Testing Docker with hello-world container...${NC}"
    docker run hello-world
}

# -----------------------------------------------------------------------------
# Function: setup_docker_user
# Description: Optional step to create a user and add them to the docker group.
# -----------------------------------------------------------------------------
setup_docker_user() {
    echo ""
    read -p "Would you like to create a new user for Docker? (y/n): " create_user

    if [[ ! $create_user =~ ^[Yy]$ ]]; then
        echo -e "${YELLOW}Skipping user creation.${NC}"
        echo -e "${YELLOW}Note: To use Docker as a non-root user, add your user to the docker group:${NC}"
        echo -e "  sudo usermod -aG docker \$USER"
        return
    fi

    read -p "Enter username for the new Docker user: " username
    
    if id "$username" &>/dev/null; then
        echo -e "${YELLOW}User $username already exists. Adding to docker group...${NC}"
        usermod -aG docker "$username"
    else
        echo -e "${YELLOW}Creating user $username...${NC}"
        useradd -m -s /bin/bash "$username"
        
        # Shell selection logic
        echo -e "\nAvailable shells:"
        echo "1) /bin/bash (default)"
        echo "2) /bin/zsh"
        echo "3) /bin/sh"
        echo "4) Custom path"
        read -p "Select shell (1-4) [1]: " shell_choice
        
        case $shell_choice in
            2)
                if command -v zsh &>/dev/null; then
                    usermod -s /bin/zsh "$username"
                    echo -e "${GREEN}Shell set to /bin/zsh${NC}"
                else
                    echo -e "${RED}zsh not found. Installing...${NC}"
                    apt-get install -y zsh
                    usermod -s /bin/zsh "$username"
                fi
                ;;
            3)
                usermod -s /bin/sh "$username"
                echo -e "${GREEN}Shell set to /bin/sh${NC}"
                ;;
            4)
                read -p "Enter custom shell path: " custom_shell
                if [ -f "$custom_shell" ]; then
                    usermod -s "$custom_shell" "$username"
                    echo -e "${GREEN}Shell set to $custom_shell${NC}"
                else
                    echo -e "${RED}Shell not found. Keeping default /bin/bash${NC}"
                fi
                ;;
            *)
                echo -e "${GREEN}Using default shell /bin/bash${NC}"
                ;;
        esac
        
        # Set password
        echo -e "\n${YELLOW}Set password for user $username:${NC}"
        passwd "$username"
        
        # Add to group
        echo -e "${YELLOW}Adding $username to docker group...${NC}"
        usermod -aG docker "$username"
        
        echo -e "${GREEN}User $username created and added to docker group!${NC}"
    fi
}

# -----------------------------------------------------------------------------
# Function: prompt_reboot
# Description: Prompts the user to reboot.
# -----------------------------------------------------------------------------
prompt_reboot() {
    echo -e "\n${YELLOW}A reboot is recommended to ensure all changes take effect.${NC}"
    read -p "Would you like to reboot now? (y/n): " reboot_choice

    if [[ $reboot_choice =~ ^[Yy]$ ]]; then
        echo -e "${GREEN}Rebooting system...${NC}"
        reboot
    else
        echo -e "${YELLOW}Please remember to reboot your system later.${NC}"
        echo -e "${GREEN}Installation complete!${NC}"
    fi
}

# -----------------------------------------------------------------------------
# Main execution flow
# -----------------------------------------------------------------------------
main() {
    check_root
    detect_os

    echo -e "${GREEN}Starting Docker installation on $DISTRO_ID...${NC}\n"

    update_system
    install_prerequisites
    setup_docker_repo
    install_docker_engine
    verify_installation

    echo -e "\n${GREEN}Docker installation completed successfully!${NC}\n"

    setup_docker_user
    prompt_reboot
}

# Execute main
main
